import { ModError } from '@rasm/claude-mods/errors';
import { Bash } from '@rasm/claude-mods/session/bash';
import { DetachedProcesses } from '@rasm/claude-mods/session/detached-processes';
import { Store } from '@rasm/claude-mods/session/store';
import { ToolCalls } from '@rasm/claude-mods/session/tool-calls';
import { ProcessTable } from '@rasm/process/table';
import { Script } from '@rasm/shell/syntax/script';
import type { ToolCallResult } from 'claude-code';
import { Config, ConfigProvider, Effect, HashMap, Number, Redacted, Ref, Stream, Struct, SubscriptionRef } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const shell = Bash.use((bash) => bash.shell());
const shellOver = Effect.fnUntraced(function* (spawn: (command: ChildProcess.Command, spawner: ChildProcessSpawner.ChildProcessSpawner['Service']) => ReturnType<ChildProcessSpawner.ChildProcessSpawner['Service']['spawn']>) {
    const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
    const bash = yield* Effect.provideService(
        Bash.make,
        ChildProcessSpawner.ChildProcessSpawner,
        ChildProcessSpawner.make((childCommand) => spawn(childCommand, spawner)),
    );
    return yield* bash.shell();
});
const program = (key: string, script: string) => ({ key, name: 'build', command: ChildProcess.make('bash', ['-c', script]) });

const operations = {
    Commands: Effect.succeed({
        run: Effect.fnUntraced(function* (source: string) {
            const { exec, parse } = yield* shell;
            const child = yield* parse(source).pipe(Effect.flatMap(exec));
            return yield* Effect.all({ code: child.exitCode, stdout: child.stdout.pipe(Stream.decodeText, Stream.mkString) }, { concurrency: 'unbounded' });
        }),
        argumentsOf: Effect.fnUntraced(function* (source: string, secret: string) {
            const { command, parse } = yield* shell;
            const script = yield* parse(source);
            const start = source.indexOf(secret);
            const redacted = yield* command(new Script({ ...script, redacted: [{ start, end: start + secret.length, secret: Redacted.make(secret) }] }));
            return { plain: (yield* command(script)).args, redacted: redacted.args.map((word) => (Redacted.isRedacted(word) ? { secret: Redacted.value(word) } : word)) };
        }),
        runIn: Effect.fnUntraced(function* (...variables: readonly string[]) {
            const { exec, parse } = yield* shellOver((childCommand, spawner) => spawner.spawn(ChildProcess.isStandardCommand(childCommand) && childCommand.args.at(-1) === '-0' ? ChildProcess.make('env', ['-i', ...variables, 'env', '-0']) : childCommand));
            return yield* parse('true').pipe(Effect.flatMap(exec), Effect.asVoid);
        }),
        spawnsOfSecond: Effect.fnUntraced(function* (source: string) {
            const spawned = yield* Ref.make(0);
            const { exec, parse } = yield* shellOver((childCommand, spawner) => Effect.andThen(Ref.update(spawned, Number.increment), spawner.spawn(childCommand)));
            const run = parse(source).pipe(
                Effect.flatMap(exec),
                Effect.flatMap(({ exitCode }) => exitCode),
                Effect.andThen(Ref.get(spawned)),
            );
            const first = yield* run;
            return (yield* run) - first;
        }),
        runUnnamed: Effect.fnUntraced(function* (source: string) {
            const last = yield* Ref.make(0);
            const { exec, parse } = yield* shellOver((childCommand, spawner) =>
                spawner.spawn(childCommand).pipe(
                    Effect.tap(({ pid }) => Ref.set(last, pid)),
                    Effect.map((child) => ChildProcessSpawner.makeHandle({ ...child, pid: ChildProcessSpawner.ProcessId(0) })),
                ),
            );
            const { message } = yield* parse(source).pipe(Effect.flatMap(exec), Effect.flip);
            return { message, pid: yield* Ref.get(last) };
        }),
    }),
    Programs: DetachedProcesses.useSync(({ claim, find, loadId, start, stop, wait }) => {
        const findChild = (key: string) => Effect.flatMap(find(key), Effect.fromOption);
        return {
            start: (key: string, script: string) => Effect.map(start(program(key, script)), (child): object => ({ ...child, stdout: child.stdout, stderr: child.stderr })),
            startFor: Effect.fnUntraced(function* (owner: number, script: string) {
                const [store, data] = yield* Effect.all([Store, Config.String('CLAUDE_PLUGIN_DATA')]);
                const refusing = Store.of({ ...store, set: (key) => ModError.of({ _tag: 'Denied', event: 'store.set' }, key) });
                const detached = yield* DetachedProcesses.make.pipe(Effect.provideService(Store, refusing), Effect.provide(ProcessTable.layer));
                return yield* detached.start(program('worker', script)).pipe(Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromUnknown({ CLAUDE_PLUGIN_DATA: data, CLAUDE_PID: `${owner}` })), Effect.asVoid);
            }),
            claim: (key: string) =>
                findChild(key).pipe(
                    Effect.flatMap(claim),
                    Effect.map((child) => child.loadId === loadId),
                ),
            stop: (key: string, seconds: number) => Effect.flatMap(findChild(key), (child) => stop(child, { forceKillAfter: `${seconds} seconds` })),
            wait: (key: string) => Effect.flatMap(findChild(key), wait),
        };
    }),
    Calls: ToolCalls.useSync(({ track, records }) => ({
        bash: (source: string, result: ToolCallResult) =>
            track({ tool: 'Bash', tool_use_id: source, command: source }, Effect.succeed(result)).pipe(Effect.andThen(SubscriptionRef.get(records)), Effect.map(HashMap.get(source)), Effect.flatMap(Effect.fromOption), Effect.map(Struct.pick(['outcome', 'programs', 'changes', 'opaque']))),
    })),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { operations };
