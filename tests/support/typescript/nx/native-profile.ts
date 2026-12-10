import { join } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { run } from '@rasm/process/child/run';
import { ProcessTree } from '@rasm/process/tree';
import { Array, Effect, Fiber, FileSystem, Match, Option, Ref, Schedule, Schema, Stream, Struct } from 'effect';
import type { ChildProcess } from 'effect/process';

// --- [MODELS] --------------------------------------------------------------------------

const DaemonInfo = Schema.fromJsonString(Schema.Struct({ processId: Schema.Int.check(Schema.isGreaterThan(0)) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const nativeProfile = Effect.fnUntraced(function* (command: ChildProcess.Command, { directory, label, daemonData }: { readonly directory: string; readonly label: string; readonly daemonData?: string }) {
    const fs = yield* FileSystem.FileSystem;
    const handle = yield* command;
    const capture = (pid: number, role: 'main' | 'daemon' | 'plugin-worker') => {
        const output = join(directory, `${label.replaceAll(/[^\w.-]/gu, '_')}-${role}-${pid}.sample.txt`);
        return run(['/usr/bin/sample', String(pid), '1', '1', '-mayDie', '-file', output]).pipe(
            Effect.andThen(fs.stat(output)),
            Effect.filterOrFail(
                ({ size }) => size > 0n,
                () => NxError.of({ _tag: 'Refused', detail: 'native sampler wrote an empty profile' }, output),
            ),
            Effect.as({ pid, role, output }),
        );
    };
    const main = yield* Effect.forkScoped(capture(handle.pid, 'main'));
    const captured = yield* Ref.make([{ pid: Number(handle.pid), fiber: main }]);
    const discover = Effect.gen(function* () {
        const daemon = yield* Option.fromUndefinedOr(daemonData).pipe(
            Option.map((data) =>
                fs.readFileString(join(data, 'd/server-process.json')).pipe(
                    Effect.flatMap(Schema.decodeEffect(DaemonInfo)),
                    Effect.asSome,
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
                ),
            ),
            Effect.transposeOption,
            Effect.map(Option.flatten),
        );
        const tree = yield* ProcessTree.read;
        const daemonPid = Option.map(daemon, Struct.get('processId'));
        const related = [Number(handle.pid), ...Option.toArray(daemonPid)].flatMap((root) => Option.match(tree.subtree(root), { onNone: () => [], onSome: ({ processes }) => processes }));
        const seen = new Set((yield* Ref.get(captured)).map(Struct.get('pid')));
        const pending = Array.dedupeWith(related, (left, right) => left.pid === right.pid)
            .filter(({ pid }) => !seen.has(pid))
            .flatMap(({ pid, command: args }): readonly { readonly pid: number; readonly role: 'daemon' | 'plugin-worker' }[] =>
                Match.value({ daemon: Option.exists(daemonPid, (held) => held === pid), worker: /[\\/]plugin-worker\.[cm]?[jt]s(?:\s|$)/u.test(args) }).pipe(
                    Match.when({ daemon: true }, () => [{ pid, role: 'daemon' as const }]),
                    Match.when({ worker: true }, () => [{ pid, role: 'plugin-worker' as const }]),
                    Match.orElse(() => []),
                ),
            );
        const additions = yield* Effect.forEach(pending, ({ pid, role }) => Effect.forkScoped(capture(pid, role)).pipe(Effect.map((fiber) => ({ pid, fiber }))));
        yield* Ref.update(captured, (prior) => [...prior, ...additions]);
        return yield* handle.isRunning;
    });
    const [result] = yield* Effect.all(
        [Effect.all({ stdout: handle.stdout.pipe(Stream.decodeText, Stream.mkString), stderr: handle.stderr.pipe(Stream.decodeText, Stream.mkString), status: handle.exitStatus }, { concurrency: 'unbounded' }), discover.pipe(Effect.repeat({ schedule: Schedule.spaced('25 millis'), until: (running) => !running }))],
        { concurrency: 'unbounded' },
    );
    yield* Effect.filterOrFail(
        Effect.succeed(result.status),
        (status) => status._tag === 'Exited' && status.code === 0,
        () => NxError.of({ _tag: 'Refused', detail: 'profiled Nx process failed', findings: [result.stderr] }, label),
    );
    const samples = yield* Fiber.joinAll((yield* Ref.get(captured)).map(Struct.get('fiber')));
    yield* Effect.when(NxError.of({ _tag: 'Missing', expected: 'native daemon profile' }, label), Effect.succeed(daemonData !== undefined && !samples.some(({ role }) => role === 'daemon')));
    return { stdout: result.stdout, nativeSamples: samples };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { nativeProfile };
