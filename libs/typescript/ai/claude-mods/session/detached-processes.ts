import { DetachedProcess } from '@rasm/process/detached';
import { ProcessTable } from '@rasm/process/table';
import { Array, Config, Context, Duration, Effect, Exit, type FileSystem, Layer, Option, Path, Ref, Schema, String, Struct, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import type { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { ModError } from '#/errors';
import { PluginLayout } from '#/plugin/layout';
import { Engine } from '#/session/engine';
import { Store } from '#/session/store';

// --- [TYPES] ---------------------------------------------------------------------------

const Cleanup = Schema.TaggedUnion({ Stop: { forceKillAfter: Schema.optionalKey(Schema.Duration) }, Release: {} });
const STOP = Cleanup.cases.Stop.make({});

class Child extends DetachedProcess.extend<Child>('@rasm/claude-mods/session/detached-processes/Child')({
    key: Schema.String,
    name: Schema.String,
    session: Schema.String,
    owner: Schema.Struct({ pid: Schema.Int, instance: Schema.optionalKey(Schema.String) }),
    loadId: Schema.String,
    cleanup: Schema.optionalKey(Cleanup),
}) {}

const Starting = Schema.TaggedStruct('Starting', Struct.omit(Child.fields, ['pid', 'start', 'instance', 'cleanup']));
const Stored = Schema.Union([Child.pipe(Schema.encodeKeys({ loadId: 'copy' })), Starting.pipe(Schema.encodeKeys({ loadId: 'copy' }))]);
const Ending = Schema.TaggedUnion({ Exited: { code: Schema.Int, end: Schema.DateTimeUtc }, Lost: {} });

class DetachedProcesses extends Context.Service<DetachedProcesses>()('@rasm/claude-mods/session/detached-processes/DetachedProcesses', {
    make: Effect.gen(function* () {
        const [engine, store, table, path, random] = yield* Effect.all([Engine, Store, ProcessTable, Path.Path, SecureRandom.SecureRandom]);
        const loadId = yield* random.uuidV7();
        const context = yield* Effect.context<ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem>();
        const provide = Effect.provideContext(Context.merge(context, DetachedProcess.executable(['node', path.join(engine.plugin.root, PluginLayout.supervisor)])));

        // --- [OWNERSHIP]

        const ending = yield* Ref.make(Option.none<string>());
        const parent = Effect.gen(function* () {
            const pid = yield* Config.Int('CLAUDE_PID');
            const instance = yield* Effect.fromOption(yield* table.instance(pid), () => ModError.of({ _tag: 'Unconfigured', missing: ['CLAUDE_PID'] }, `process ${pid}`));
            return { pid, instance };
        });
        const write = Effect.fnUntraced(function* <A extends typeof Stored.Type>(next: A, previous?: typeof Stored.Type) {
            const key = keyOf(next);
            const expected = Option.fromUndefinedOr(previous);
            const changed = yield* store.update(key, Stored, (current) => (same(current, expected) ? Option.some(next) : Option.none()));
            const committed = Option.isSome(changed) || ('pid' in next && active(next) && same(yield* store.get(key, Stored), Option.some(next)));
            return yield* committed ? Effect.succeed(next) : ModError.of({ _tag: 'Conflict', owner: key }, key);
        });
        const read = (key: string) =>
            store
                .get(key, Stored)
                .pipe(
                    Effect.map(Option.filter((record) => keyOf(record) === key)),
                    Effect.flatMap(
                        Option.match({ onNone: () => Effect.succeedNone, onSome: (record) => ('pid' in record ? Effect.succeedSome(record) : Effect.flatMap(provide(DetachedProcess.read(record.folder)), (receipt) => Effect.transposeOption(Option.map(receipt, (process) => write(attach(record, process), record))))) }),
                    ),
                    Effect.retry({ while: (error) => error._tag === 'ModError' && error.reason._tag === 'Conflict' }),
                );
        const listBy = Effect.fnUntraced(function* (prefix: string) {
            const keys = yield* engine.store.keys();
            const records = yield* Effect.forEach(keys.filter(String.startsWith(prefix)), (key) => Effect.option(read(key)), { concurrency: 'unbounded' });
            return Array.getSomes(records.map(Option.flatten));
        });
        const sessionChildren = (session: string) => listBy(keyOf({ session, key: '' }));
        const list = Effect.flatMap(engine.session.id(), sessionChildren);

        // --- [CLEANUP]

        const forget = Effect.fnUntraced(function* (expected: typeof Stored.Type) {
            const key = keyOf(expected);
            const { value, version } = yield* engine.store.get(key, { isVersioned: true });
            return yield* same(Option.fromUndefinedOr(yield* decode(value)), Option.some(expected)) ? Effect.asVoid(engine.store.delete(key, { ifVersion: version })) : Effect.void;
        });
        const finish = Effect.fnUntraced(function* (child: Child, cleanup: typeof Cleanup.Type, run?: typeof engine.process.run, expected: typeof Stored.Type = child) {
            const held = yield* write(Child.make({ ...child, cleanup }), expected);
            yield* provide(Cleanup.match(cleanup, { Stop: (options) => child.stop({ ...options, ...(run !== undefined && { run }) }), Release: () => child.release() }));
            yield* forget(held);
        });
        const stopAll = (run?: typeof engine.process.run) => Effect.validate((child: Child) => finish(child, STOP, run), { concurrency: 'unbounded', discard: true });
        const reconcile = Effect.flatMap(listBy('detached/'), (children) =>
            Effect.validate(
                Map.groupBy(children, (child) => (active(child) ? child.owner.pid : undefined)),
                ([pid, owned]) =>
                    Effect.flatMap(pid === undefined ? Effect.succeedNone : table.instance(pid), (instance) =>
                        Effect.validate(
                            owned.filter(({ owner }) => !Option.exists(instance, (current) => owner.instance === undefined || current === owner.instance)),
                            (child) => finish(child, child.cleanup ?? STOP),
                            { concurrency: 'unbounded', discard: true },
                        ),
                    ),
                { concurrency: 'unbounded', discard: true },
            ),
        );
        yield* engine.session.onEnd(() =>
            engine.session.id().pipe(
                Effect.tap((session) => Ref.set(ending, Option.some(session))),
                Effect.flatMap(sessionChildren),
                Effect.flatMap(stopAll(engine.process.run)),
                Effect.timeoutOption('500 millis'),
            ),
        );
        yield* Effect.forkScoped(Effect.ignore(reconcile, { log: 'Warn', message: 'ending orphaned processes failed' }));

        // --- [SESSION]

        return {
            loadId,
            list: Effect.map(list, Array.filter(active)),
            start: Effect.fnUntraced(function* ({ key, name, command }: { readonly key: string; readonly name: string; readonly command: ChildProcess.StandardCommand }) {
                const [session, data, id, owner] = yield* Effect.all([engine.session.id(), Config.String('CLAUDE_PLUGIN_DATA'), random.uuidV7(), parent]);
                const pending = Starting.make({ key, name, session, owner, loadId, folder: path.join(data, 'detached', id) });
                const open = Effect.flatMap(Ref.get(ending), (closed) => (Option.contains(closed, session) ? Effect.interrupt : Effect.void));
                const abort = (process: DetachedProcess) => finish(attach(pending, process), STOP, engine.process.run, pending).pipe(Effect.catchReason('ModError', 'Conflict', () => Effect.void));
                return yield* Effect.uninterruptibleMask((restore) =>
                    Effect.gen(function* () {
                        yield* Effect.onExitIf(restore(Effect.andThen(write(pending), open)), Exit.isFailure, () => forget(pending));
                        const process = yield* Effect.onExitIf(provide(DetachedProcess.start(command, pending.folder)), Exit.isFailure, (exit) =>
                            Effect.flatMap(
                                provide(DetachedProcess.read(pending.folder)),
                                Option.match({ onSome: abort, onNone: () => (Option.exists(Exit.findErrorOption(exit), (error) => 'reason' in error && (error.reason._tag === 'Exited' || error.reason._tag === 'NotFound' || error.reason._tag === 'BadArgument')) ? forget(pending) : Effect.void) }),
                            ),
                        );
                        return yield* Effect.onExitIf(restore(Effect.andThen(open, () => write(attach(pending, process), pending))), Exit.isFailure, () => abort(process));
                    }),
                );
            }),
            find: (key: string) => Effect.flatMap(engine.session.id(), (session) => Effect.map(read(keyOf({ session, key })), Option.filter(active))),
            claim: (child: Child) => Effect.flatMap(parent, (owner) => write(Child.make({ ...child, owner, loadId }), child)),
            wait: (child: Child) => provide(Effect.map(child.wait(), Option.match({ onNone: () => Ending.cases.Lost.make({}), onSome: (exit) => Ending.cases.Exited.make(exit) }))),
            kill: (child: Child, signal: ChildProcess.Signal) => Effect.ignore(provide(child.signal(signal)), { log: 'Warn', message: `signal ${signal} to process group ${child.pid} failed` }),
            release: (child: Child) => finish(child, Cleanup.cases.Release.make({})),
            stop: (child: Child, options?: Pick<ChildProcess.KillOptions, 'forceKillAfter'>) => finish(child, UndefinedOr.map(options?.forceKillAfter, (value) => Cleanup.cases.Stop.make({ forceKillAfter: Duration.fromInputUnsafe(value) })) ?? STOP),
            stopSession: Effect.flatMap(list, stopAll()),
            reconcile,
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(ProcessTable.layer));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const active = (child: Child) => child.cleanup === undefined;
const attach = (record: typeof Starting.Type, process: DetachedProcess) => Child.make({ ...Struct.omit(record, ['_tag']), ...process });
const decode = Schema.decodeUnknownEffect(Schema.UndefinedOr(Schema.toCodecJson(Stored)));
const keyOf = ({ session, key }: Pick<Child, 'key' | 'session'>) => `detached/${session}/${key}`;
const same = Option.makeEquivalence(Schema.toEquivalence(Stored));

// --- [EXPORTS] -------------------------------------------------------------------------

export { DetachedProcesses };
