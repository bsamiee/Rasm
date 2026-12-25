import { DetachedProcess } from '@rasm/process/detached';
import { ProcessTable } from '@rasm/process/table';
import { Array, Config, Context, Data, type DateTime, Effect, Fiber, FileSystem, Layer, Option, Path, Schema, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import type { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { ModError } from '#/errors';
import { Engine } from '#/session/engine';
import { Store } from '#/session/store';

// --- [TYPES] ---------------------------------------------------------------------------

type Ending = Data.TaggedEnum<{ Exited: { readonly code: number; readonly end: DateTime.Utc }; Lost: object }>;

const Ending = Data.taggedEnum<Ending>();

class Child extends DetachedProcess.extend<Child>('@rasm/claude-mods/session/detached-processes/Child')({ key: Schema.String, name: Schema.String, session: Schema.String, owner: Schema.Struct({ pid: Schema.Int, instance: Schema.optionalKey(Schema.String) }), loadId: Schema.String }) {}

const Stored = Child.pipe(Schema.encodeKeys({ loadId: 'copy' }));

class DetachedProcesses extends Context.Service<DetachedProcesses>()('@rasm/claude-mods/session/detached-processes/DetachedProcesses', {
    make: Effect.gen(function* () {
        const [engine, store, table, fs, path, random, scope] = yield* Effect.all([Engine, Store, ProcessTable, FileSystem.FileSystem, Path.Path, SecureRandom.SecureRandom, Effect.scope]);
        const loadId = yield* random.uuidV7();
        const provide = Effect.provideContext(yield* Effect.context<ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem>());
        const keyOf = ({ session, key }: Pick<Child, 'key' | 'session'>) => `detached/${session}/${key}`;
        const forget = (child: Child) => engine.store.delete(keyOf(child));
        const readStored = Effect.fnUntraced(function* (prefix: string) {
            const keys = yield* engine.store.keys();
            const children = yield* Effect.forEach(keys.filter(String.startsWith(prefix)), (key) => Effect.option(store.get(key, Stored)), { concurrency: 'unbounded' });
            return Array.getSomes(children.map(Option.flatten));
        });
        const list = Effect.flatMap(engine.session.id(), (session) => readStored(keyOf({ session, key: '' })));
        const stop = (child: Child, options?: Pick<ChildProcess.KillOptions, 'forceKillAfter'>) => provide(Effect.andThen(child.stop(options), forget(child)));
        const stopAll = Effect.forEach((child: Child) => stop(child), { concurrency: 'unbounded', discard: true });
        const stopOrphans = Effect.fnUntraced(function* (children: Array.NonEmptyReadonlyArray<Child>) {
            const running = yield* table.processes;
            yield* stopAll(children.filter(({ owner }) => !running.some(({ pid, instance }) => pid === owner.pid && instance === (owner.instance ?? instance))));
        });
        const reconcile = Effect.flatMap(readStored('detached/'), Array.match({ onEmpty: () => Effect.void, onNonEmpty: stopOrphans }));
        yield* engine.session.onEnd(() =>
            Effect.flatMap(
                list,
                Effect.forEach((child) => Effect.andThen(engine.process.run(child.stopArgv()), forget(child)).pipe(Effect.forkIn(scope), Effect.flatMap(Fiber.join), Effect.timeoutOption('500 millis')), { concurrency: 'unbounded', discard: true }),
            ),
        );
        yield* Effect.forkScoped(Effect.ignore(reconcile, { log: 'Warn', message: 'ending orphaned processes failed' }));
        return {
            loadId,
            list,
            start: Effect.fnUntraced(function* ({ key, name, command }: { readonly key: string; readonly name: string; readonly command: ChildProcess.StandardCommand }) {
                const [session, data, id, ownerPid, running] = yield* Effect.all([engine.session.id(), Config.String('CLAUDE_PLUGIN_DATA'), random.uuidV7(), Config.Int('CLAUDE_PID'), table.processes]);
                const { pid, instance } = yield* Effect.fromOption(
                    Array.findFirst(running, (process) => process.pid === ownerPid),
                    () => ModError.of({ _tag: 'Unconfigured', missing: ['CLAUDE_PID'] }, `process ${ownerPid}`),
                );
                const detached = yield* provide(DetachedProcess.start(command, path.join(data, 'detached', id)));
                const child = Child.make({ ...detached, key, name, session, owner: { pid, instance }, loadId });
                yield* Effect.tapError(store.set(keyOf(child), Stored, child), () => provide(child.stop()));
                return child;
            }),
            find: (key: string) => Effect.flatMap(engine.session.id(), (session) => store.get(keyOf({ session, key }), Stored)),
            claim: (child: Child) =>
                Effect.flatMap(
                    store.update(
                        keyOf(child),
                        Stored,
                        Option.map((stored) => Child.make({ ...stored, loadId })),
                    ),
                    Effect.fromOption,
                ),
            wait: (child: Child) => provide(Effect.map(child.wait(), Option.match({ onNone: () => Ending.Lost(), onSome: Ending.Exited }))),
            kill: (child: Child, signal: ChildProcess.Signal) => Effect.ignore(provide(child.signal(signal)), { log: 'Warn', message: `signal ${signal} to process group ${child.pid} failed` }),
            release: (child: Child) => provide(child.wait()).pipe(Effect.andThen(fs.remove(child.folder, { recursive: true, force: true })), Effect.andThen(forget(child))),
            stop,
            stopSession: Effect.flatMap(list, stopAll),
            reconcile,
        };
    }),
}) {
    static readonly Child = Child;
    static readonly Ending = Ending;
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(ProcessTable.layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DetachedProcesses };
