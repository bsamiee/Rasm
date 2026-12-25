import { Bash } from '@rasm/claude-mods/session/bash';
import { DetachedProcesses } from '@rasm/claude-mods/session/detached-processes';
import { Engine } from '@rasm/claude-mods/session/engine';
import { ToolCalls } from '@rasm/claude-mods/session/tool-calls';
import { Script } from '@rasm/shell/syntax/script';
import type { ToolCallResult } from 'claude-code';
import { Context, Effect, HashMap, Layer, Number, Redacted, Ref, Stream, Struct, SubscriptionRef } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const command = Bash.layer.pipe(
    Layer.build,
    Effect.flatMap((built) => Context.get(built, Bash).shell()),
);
const shellOver = Effect.fnUntraced(function* (spawn: (command: ChildProcess.Command, spawner: ChildProcessSpawner.ChildProcessSpawner['Service']) => ReturnType<ChildProcessSpawner.ChildProcessSpawner['Service']['spawn']>) {
    const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
    return yield* command.pipe(
        Effect.provideService(
            ChildProcessSpawner.ChildProcessSpawner,
            ChildProcessSpawner.make((asked) => spawn(asked, spawner)),
        ),
    );
});

const operations = {
    Engine: Engine.useSync(({ session }) => ({ id: session.id })),
    Bash: Effect.succeed({
        run: Effect.fnUntraced(function* (source: string) {
            const { exec, parse } = yield* command;
            const child = yield* parse(source).pipe(Effect.flatMap(exec));
            return yield* Effect.all({ code: child.exitCode, stdout: child.stdout.pipe(Stream.decodeText, Stream.mkString) }, { concurrency: 'unbounded' });
        }),
        argumentsOf: Effect.fnUntraced(function* (source: string, secret: string) {
            const shell = yield* command;
            const script = yield* shell.parse(source);
            const start = source.indexOf(secret);
            const hidden = yield* shell.command(new Script({ ...script, redacted: [{ start, end: start + secret.length, shown: Redacted.make(secret) }] }));
            return { shown: (yield* shell.command(script)).args, hidden: hidden.args.map((word) => (Redacted.isRedacted(word) ? { secret: Redacted.value(word) } : word)) };
        }),
        runIn: (...variables: readonly string[]) => shellOver((asked, spawner) => spawner.spawn(ChildProcess.isStandardCommand(asked) && asked.args.at(-1) === '-0' ? ChildProcess.make('env', ['-i', ...variables, 'env', '-0']) : asked)),
        spawnsOfSecond: Effect.fnUntraced(function* (source: string) {
            const spawned = yield* Ref.make(0);
            const { exec, parse } = yield* shellOver((asked, spawner) => Effect.andThen(Ref.update(spawned, Number.increment), spawner.spawn(asked)));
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
            const { exec, parse } = yield* shellOver((asked, spawner) =>
                spawner.spawn(asked).pipe(
                    Effect.tap(({ pid }) => Ref.set(last, pid)),
                    Effect.map((child) => ChildProcessSpawner.makeHandle({ ...child, pid: ChildProcessSpawner.ProcessId(0) })),
                ),
            );
            const { message } = yield* parse(source).pipe(Effect.flatMap(exec), Effect.flip);
            return { message, pid: yield* Ref.get(last) };
        }),
    }),
    Supervised: DetachedProcesses.useSync(({ start }) => ({ start: (key: string, script: string) => start({ key, name: key, command: ChildProcess.make('sh', ['-c', script]) }) })),
    Calls: ToolCalls.useSync(({ track, records }) => ({
        bash: (source: string, result: ToolCallResult) =>
            track({ tool: 'Bash', tool_use_id: source, command: source }, Effect.succeed(result)).pipe(Effect.andThen(SubscriptionRef.get(records)), Effect.map(HashMap.get(source)), Effect.flatMap(Effect.fromOption), Effect.map(Struct.pick(['programs', 'changes'])), Effect.provide(Bash.layer)),
    })),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { operations };
