import { ModError } from '@rasm/claude-mods/errors';
import { Mod } from '@rasm/claude-mods/mod';
import { registerMod } from '@rasm/claude-mods/register';
import { Bash } from '@rasm/claude-mods/session/bash';
import { DetachedProcesses } from '@rasm/claude-mods/session/detached-processes';
import { Engine } from '@rasm/claude-mods/session/engine';
import { Store } from '@rasm/claude-mods/session/store';
import { ToolCalls } from '@rasm/claude-mods/session/tool-calls';
import { ProcessTable } from '@rasm/process/table';
import { Tree } from '@rasm/shell/syntax/tree';
import type { On, PluginOptions, ToolCallResult } from 'claude-code';
import { Array, Config, ConfigProvider, Deferred, Effect, Fiber, FileSystem, HashMap, Layer, Number, Option, Record, Redacted, Ref, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { runOperation } from '#/sample-plugin/hooks/run-operation';

// --- [VALUES] --------------------------------------------------------------------------

const reload = DetachedProcesses.make.pipe(Effect.provide(ProcessTable.layer));
const shell = Bash.use((bash) => bash.shell());

// --- [TYPES] ---------------------------------------------------------------------------

const Reservation = Schema.Struct({ folder: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isModError = Schema.is(ModError);
const program = (key: string, script: string) => ({ key, name: 'build', command: ChildProcess.make('bash', ['-c', script]) });

const shellOver = Effect.fnUntraced(function* (spawn: (command: ChildProcess.Command, spawner: ChildProcessSpawner.ChildProcessSpawner['Service']) => ReturnType<ChildProcessSpawner.ChildProcessSpawner['Service']['spawn']>) {
    const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
    const bash = yield* Effect.provideService(
        Bash.make(),
        ChildProcessSpawner.ChildProcessSpawner,
        ChildProcessSpawner.make((childCommand) => spawn(childCommand, spawner)),
    );
    return (source: string) => Effect.flatMap(bash.shell(), ({ parse, exec }) => Effect.flatMap(parse(source), exec));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const perform = runOperation<Bash | DetachedProcesses | ToolCalls>({
    Bash,
    DetachedProcesses,
    Engine,
    Commands: Effect.succeed({
        run: Effect.fnUntraced(function* (source: string) {
            const { exec, parse } = yield* shell;
            const child = yield* parse(source).pipe(Effect.flatMap(exec));
            return yield* Effect.all({ code: child.exitCode, stdout: child.stdout.pipe(Stream.decodeText, Stream.mkString) }, { concurrency: 'unbounded' });
        }),
        acrossHooks: Effect.fnUntraced(function* (source: string, nextSession: string, hook: string, ...contents: readonly string[]) {
            const engine = yield* Engine;
            const session = yield* Ref.make(yield* engine.session.id());
            const bash = yield* Effect.provideService(Bash.make(), Engine, { ...engine, session: { ...engine.session, id: () => Ref.get(session) } });
            const { parse, exec } = yield* bash.shell();
            const original = yield* parse(source);
            const run = Effect.fnUntraced(function* (script: typeof original) {
                const child = yield* exec(script);
                const stdout = yield* child.stdout.pipe(Stream.decodeText, Stream.mkString);
                return { dotglob: script.dialect.options.dotglob, stdout };
            });
            const changed = yield* Effect.forEach(contents, (text) => engine.fs.write(hook, text).pipe(Effect.andThen(parse(source)), Effect.flatMap(run)));
            yield* Ref.set(session, nextSession);
            return [yield* run(original), ...changed, yield* Effect.flatMap(parse(source), run)];
        }),
        argumentsOf: Effect.fnUntraced(function* (source: string, secret: string) {
            const { command, parse } = yield* shell;
            const script = yield* parse(source);
            const { tree } = script;
            const target = yield* Effect.fromOption(Array.findFirst(tree.nodes('Word'), (word) => Option.contains(Tree.literal(word), secret)));
            const redacted = yield* Effect.flatMap(
                script.edit((editor) => [editor.replace(target, [Redacted.make(secret)])]),
                command,
            );
            return { plain: (yield* command(script)).command.args, redacted: redacted.command.args.map((word) => (Redacted.isRedacted(word) ? { secret: Redacted.value(word) } : word)) };
        }),
        runIn: Effect.fnUntraced(function* (...variables: readonly string[]) {
            const run = yield* shellOver((childCommand, spawner) => spawner.spawn(ChildProcess.isStandardCommand(childCommand) && childCommand.args.at(-1) === '-0' ? ChildProcess.make('env', ['-i', ...variables, 'env', '-0']) : childCommand));
            return yield* Effect.asVoid(run('true'));
        }),
        spawnsOfSecond: Effect.fnUntraced(function* (source: string) {
            const spawned = yield* Ref.make(0);
            const run = yield* shellOver((childCommand, spawner) => Effect.andThen(Ref.update(spawned, Number.increment), spawner.spawn(childCommand)));
            const count = run(source).pipe(Effect.flatMap(Struct.get('exitCode')), Effect.andThen(Ref.get(spawned)));
            const first = yield* count;
            return (yield* count) - first;
        }),
        runUnnamed: Effect.fnUntraced(function* (source: string) {
            const last = yield* Ref.make(0);
            const run = yield* shellOver((childCommand, spawner) =>
                spawner.spawn(childCommand).pipe(
                    Effect.tap(({ pid }) => Ref.set(last, pid)),
                    Effect.map((child) => ChildProcessSpawner.makeHandle({ ...child, pid: ChildProcessSpawner.ProcessId(0) })),
                ),
            );
            const { message } = yield* Effect.flip(run(source));
            return { message, pid: yield* Ref.get(last) };
        }),
    }),
    Programs: DetachedProcesses.useSync(({ claim, find, kill, release, start, stop, stopSession, wait }) => {
        const findChild = (key: string) => Effect.flatMap(find(key), Effect.fromOption);
        const details = ({ pid, key, folder, session, loadId, stdout, stderr }: Effect.Success<ReturnType<typeof start>>) => ({ pid, key, folder, session, loadId, stdout, stderr });
        const beforeSpawn = Effect.fnUntraced(function* <E>(action: Effect.Effect<unknown, E>) {
            const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
            const intercepted = ChildProcessSpawner.make((command) => Effect.andThen(ChildProcess.isStandardCommand(command) && command.command === 'node' ? Effect.orDie(action) : Effect.void, spawner.spawn(command)));
            return yield* DetachedProcesses.make.pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, intercepted), Effect.provide(ProcessTable.layer));
        });
        const beforePublication = Effect.fnUntraced(function* (key: string, script: string) {
            const [store, publishing] = yield* Effect.all([Store, Deferred.make<void>()]);
            const promote = yield* Effect.cached(Effect.orDie(findChild(key)));
            const pause = Effect.flatMap(Deferred.succeed(publishing, undefined), (first) => (first ? Effect.never : promote));
            const paused = Store.of({
                ...store,
                update: (entry, schema, change, backoff) =>
                    store.get(entry, schema).pipe(
                        Effect.tap((previous) => (Option.isSome(previous) ? pause : Effect.void)),
                        Effect.andThen(store.update(entry, schema, change, backoff)),
                    ),
            });
            const launcher = yield* Effect.provideService(reload, Store, paused);
            const launch = yield* Effect.forkChild(launcher.start(program(key, script)));
            yield* Effect.raceFirst(Deferred.await(publishing), Fiber.join(launch));
            return { launch, launcher, promote };
        });
        return {
            start: (key: string, script: string) => Effect.map(start(program(key, script)), details),
            interruptLaunch: Effect.fnUntraced(function* (key: string) {
                const [engine, store, fs, dispatch] = yield* Effect.all([Engine, Store, FileSystem.FileSystem, Deferred.make<void>()]);
                const launcher = yield* Deferred.succeed(dispatch, undefined).pipe(Effect.andThen(Effect.never), beforeSpawn);
                const launch = yield* Effect.forkChild(launcher.start(program(key, 'echo started > "$HOME/started"')));
                yield* Effect.raceFirst(Deferred.await(dispatch), Fiber.join(launch));
                const entry = `detached/${yield* engine.session.id()}/${key}`;
                const { folder } = yield* store.get(entry, Reservation).pipe(Effect.flatMap(Effect.fromOption));
                yield* fs.makeDirectory(folder);
                const { exitCode } = yield* engine.process.run(['ln', `${folder}.pending`, `${folder}/reserved`]);
                yield* launcher.stopSession();
                yield* Fiber.interrupt(launch);
                return { exitCode, pending: yield* fs.exists(`${folder}.pending`), record: yield* find(key) };
            }),
            stopDuringLaunch: Effect.fnUntraced(function* (key: string) {
                const launcher = yield* beforeSpawn(stopSession());
                return yield* launcher.start(program(key, 'echo started > "$HOME/started"')).pipe(
                    Effect.asVoid,
                    Effect.onExit(() => stopSession()),
                );
            }),
            startFor: Effect.fnUntraced(function* (owner: number, script: string) {
                const [store, data] = yield* Effect.all([Store, Config.String('CLAUDE_PLUGIN_DATA')]);
                const refusing = Store.of({ ...store, update: (key) => ModError.of({ _tag: 'Denied', event: 'store.set' }, key) });
                const detached = yield* Effect.provideService(reload, Store, refusing);
                return yield* detached.start(program('denied', script)).pipe(Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromUnknown({ CLAUDE_PLUGIN_DATA: data, CLAUDE_PID: `${owner}` })), Effect.asVoid);
            }),
            recover: Effect.fnUntraced(function* (key: string, script: string) {
                const { launch, promote } = yield* beforePublication(key, script);
                const child = yield* promote;
                yield* Fiber.interrupt(launch);
                return details(child);
            }),
            stopDuringPromotion: Effect.fnUntraced(function* (key: string, script: string) {
                const { launch, launcher, promote } = yield* beforePublication(key, script);
                yield* Fiber.interrupt(launch);
                yield* launcher.stopSession();
                return details(yield* promote);
            }),
            claim: Effect.fnUntraced(function* (key: string) {
                const previous = yield* findChild(key);
                const next = yield* reload;
                yield* next.claim(previous);
                const stale = yield* Effect.all({ claim: Effect.flip(Effect.asVoid(claim(previous))), kill: Effect.flip(kill(previous, 'SIGTERM')), stop: Effect.flip(stop(previous)), release: Effect.flip(release(previous)) });
                return { loadId: next.loadId, stale: Record.map(stale, (error) => (isModError(error) ? error.reason : error)) };
            }),
            replace: Effect.fnUntraced(function* (key: string, script: string) {
                const [engine, previous] = yield* Effect.all([Engine, findChild(key)]);
                const former = yield* beforeSpawn(Effect.andThen(engine.store.delete(`detached/${previous.session}/${key}`), start(program(key, script))));
                yield* former.stop(previous);
                return yield* Effect.map(findChild(key), details);
            }),
            finishWithoutSupervisor: Effect.fnUntraced(function* (key: string, operation: 'stop' | 'release') {
                const engine = yield* Engine;
                const child = yield* findChild(key);
                const missing = yield* Effect.provideService(reload, Engine, { ...engine, plugin: { ...engine.plugin, root: child.folder } });
                const request = operation === 'release' ? missing.release(child) : Effect.asVoid(missing.stop(child));
                yield* Effect.onExit(request, () => missing.stopSession((candidate) => candidate === key));
            }),
            stop: (key: string, seconds: number) => Effect.asVoid(stop(key, { forceKillAfter: `${seconds} seconds` })),
            wait: (key: string) => findChild(key).pipe(Effect.flatMap(wait), Effect.map(Option.getOrNull)),
            interruptWait: Effect.fnUntraced(function* (key: string) {
                const child = yield* findChild(key);
                const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
                const interrupted = ChildProcessSpawner.make((command) => Effect.tap(spawner.spawn(command), (handle) => handle.kill({ killSignal: 'SIGKILL' })));
                const observer = yield* Effect.provideService(reload, ChildProcessSpawner.ChildProcessSpawner, interrupted);
                return yield* observer.wait(child);
            }),
        };
    }),
    Calls: ToolCalls.useSync(({ track, records }) => ({
        bash: (source: string, result: ToolCallResult) =>
            track({ tool: 'Bash', tool_use_id: source, command: source }, Effect.succeed(result)).pipe(Effect.andThen(SubscriptionRef.get(records)), Effect.map(HashMap.get(source)), Effect.flatMap(Effect.fromOption), Effect.map(Struct.pick(['outcome', 'programs', 'changes', 'opaque']))),
    })),
});

const mod = new Mod({ layer: Layer.mergeAll(Bash.layer({ programs: [{ name: 'paint', flags: '--out=', values: { '--out': { roles: ['write'] } } }] }), DetachedProcesses.layer, ToolCalls.layer), commands: { evaluate: { description: 'Runs one operation', run: (e) => perform(e.args) } } });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const register = (on: On, options: PluginOptions) => {
    registerMod(on, options, mod);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
