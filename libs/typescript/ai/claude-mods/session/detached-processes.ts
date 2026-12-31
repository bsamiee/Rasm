import { DetachedProcess } from '@rasm/process/detached';
import { ProcessTable } from '@rasm/process/table';
import { Array, Cache, Config, Context, Duration, Effect, Exit, type FileSystem, Function, Layer, Option, Path, Ref, Schema, String, Struct, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import type { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { ModError } from '#/errors';
import { PluginLayout } from '#/plugin/layout';
import { Engine } from '#/session/engine';
import { Store } from '#/session/store';

// --- [TYPES] ---------------------------------------------------------------------------

const Cleanup = Schema.TaggedUnion({ Stop: { forceKillAfter: Schema.optionalKey(Schema.Duration) }, Release: {} });

class Child extends DetachedProcess.extend<Child>('@rasm/claude-mods/session/detached-processes/Child')({ ...Struct.Record(['key', 'name', 'session', 'loadId'], Schema.String), owner: Schema.Struct({ pid: Schema.Int, instance: Schema.optionalKey(Schema.String) }), cleanup: Schema.optionalKey(Cleanup) }) {}

const Launch = Schema.Struct(Struct.omit(Child.fields, ['pid', 'start', 'instance', 'cleanup']));
const Starting = Schema.TaggedStruct('Starting', { ...Launch.fields, cleanup: Schema.optionalKey(Cleanup.cases.Stop) });
const Stored = Schema.Union([Child.pipe(Schema.encodeKeys({ loadId: 'copy' })), Starting.pipe(Schema.encodeKeys({ loadId: 'copy' }))]);

class DetachedProcesses extends Context.Service<DetachedProcesses>()('@rasm/claude-mods/session/detached-processes/DetachedProcesses', {
    make: Effect.gen(function* () {
        const [engine, store, table, path, random] = yield* Effect.all([Engine, Store, ProcessTable, Path.Path, SecureRandom.SecureRandom]);
        const loadId = yield* random.uuidV7();
        const context = yield* Effect.context<ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem | Path.Path | SecureRandom.SecureRandom>();
        const provide = Effect.provideContext(Context.add(context, DetachedProcess.Executable, ['node', path.join(engine.plugin.root, PluginLayout.supervisor)]));
        const ending = yield* Ref.make(Option.none<string>());

        // --- [OWNERSHIP]

        const parent = Effect.gen(function* () {
            const pid = yield* Config.Int('CLAUDE_PID');
            const instance = yield* Effect.fromOption(yield* table.instance(pid), () => ModError.of({ _tag: 'Unconfigured', missing: ['CLAUDE_PID'] }, `process ${pid}`));
            return { pid, instance };
        });

        const get = (key: string) =>
            Effect.filterOrFail(
                store.get(key, Stored),
                (current) => !Option.exists(current, (record) => keyOf(record) !== key),
                () => ModError.of({ _tag: 'InvalidReply' }, key),
            );

        const sessionKey = (key = '') => Effect.map(engine.session.id(), (session) => keyOf({ session, key }));

        const visit =
            <E>(use: (record: typeof Stored.Type) => Effect.Effect<Option.Option<Child>, E>) =>
            (key: string) =>
                Effect.flatMap(get(key), Option.match({ onNone: () => Effect.succeedNone, onSome: use }));

        const each = <E>(prefix: string, use: (key: string) => Effect.Effect<Option.Option<Child>, E>) =>
            engine.store.keys().pipe(
                Effect.flatMap((keys) => Effect.validate(keys.filter(String.startsWith(prefix)), use, { concurrency: 'unbounded' })),
                Effect.map(Array.getSomes),
            );

        const update = (key: string, change: (current: Option.Option<typeof Stored.Type>) => Option.Option<typeof Stored.Type>) => Effect.flatMap(store.update(key, Stored, change), (changed) => Effect.fromOption(changed, () => conflict(key)));

        const write = <A extends typeof Stored.Type>(next: A, accepts: (current: Option.Option<typeof Stored.Type>) => boolean) =>
            Effect.as(
                update(keyOf(next), (current) => (accepts(current) ? Option.some(next) : Option.none())),
                next,
            );

        const forget = Effect.fnUntraced(function* (expected: typeof Stored.Type) {
            const key = keyOf(expected);
            const { value, version } = yield* engine.store.get(key, { isVersioned: true });
            const current = value === undefined ? undefined : yield* decode(value);
            const matches = current !== undefined && ('pid' in current || 'pid' in expected ? same(current, expected) : sameLaunch(current, expected));
            return yield* matches ? Effect.asVoid(engine.store.delete(key, { ifVersion: version })) : Effect.void;
        });

        // --- [PUBLICATION]

        const promote = (pending: typeof Starting.Type, process: DetachedProcess) => {
            const child = Child.make({ ...Struct.omit(pending, ['_tag']), ...process });
            return write(
                child,
                Option.exists((current) => same(pending, current) || same(child, current)),
            );
        };

        const recover = Effect.fnUntraced(function* (pending: typeof Starting.Type) {
            const { cleanup, folder } = pending;
            const absent = cleanup === undefined ? !(yield* provide(DetachedProcess.pending(pending))) : yield* provide(DetachedProcess.cancel(pending));
            return yield* absent
                ? Effect.andThen(forget(pending), Effect.succeedNone)
                : provide(DetachedProcess.read(folder)).pipe(
                      Effect.flatMap((receipt) => Effect.fromOption(receipt, () => conflict(keyOf(pending)))),
                      Effect.flatMap((process) => promote(pending, process)),
                      Effect.asSome,
                  );
        });

        const resolve = (record: typeof Stored.Type) => ('pid' in record ? Effect.succeedSome(record) : recover(record));
        const visible = visit((record) => (record.cleanup === undefined ? resolve(record) : Effect.succeedNone));

        // --- [CLEANUP]

        const finish = Effect.fnUntraced(function* (record: typeof Stored.Type, request: typeof Cleanup.Type = STOP, run?: typeof engine.process.run) {
            const matches = 'pid' in record ? same : sameLaunch;
            const mark = Option.flatMap((current: typeof Stored.Type) => {
                const cleanup = current.cleanup ?? request;
                const next = 'pid' in current ? Child.make({ ...current, cleanup }) : Cleanup.match(cleanup, { Stop: (stop) => Starting.make({ ...current, cleanup: stop }), Release: Function.constUndefined });
                return matches(record, current) && current.cleanup?._tag !== 'Release' ? Option.fromUndefinedOr(next) : Option.none();
            });
            const held = yield* record.cleanup === undefined ? update(keyOf(record), mark) : Effect.succeed(record);
            const dispose = (process: Child) => provide(Cleanup.match(held.cleanup ?? request, { Stop: (options) => process.stop(options, run), Release: () => process.release(run) })).pipe(Effect.andThen(forget(process)));
            return yield* Effect.tap(resolve(held), Option.match({ onNone: () => Effect.void, onSome: dispose }));
        });

        const end = (session: string, matches: (key: string) => boolean, run?: typeof engine.process.run) =>
            each(
                keyOf({ session, key: '' }),
                visit((record) => (matches(record.key) ? finish(record, STOP, run) : Effect.succeedNone)),
            ).pipe(Effect.asVoid);

        const reconcile = Effect.gen(function* () {
            const instances = yield* Cache.make({ capacity: Infinity, lookup: table.instance });
            const reconcileOwner = visit(
                Effect.fnUntraced(function* (record) {
                    const { owner, cleanup } = record;
                    const alive = cleanup === undefined && Option.exists(yield* Cache.get(instances, owner.pid), (current) => owner.instance === undefined || current === owner.instance);
                    return yield* alive ? resolve(record).pipe(Effect.catchReason('ModError', 'Conflict', () => Effect.succeedNone)) : finish(record);
                }),
            );
            yield* each(`${DIRECTORY}/`, reconcileOwner);
        });

        yield* engine.session.onEnd(({ sessionId }) => Ref.set(ending, Option.some(sessionId)).pipe(Effect.andThen(end(sessionId, Function.constTrue, engine.process.run)), Effect.timeoutOption('500 millis')));
        yield* Effect.forkScoped(Effect.ignore(reconcile, { log: 'Warn', message: 'ending orphaned processes failed' }));

        // --- [SESSION]

        return {
            loadId,
            list: Effect.flatMap(sessionKey(), (prefix) => each(prefix, visible)),
            start: Effect.fnUntraced(function* ({ key, name, command }: { readonly key: string; readonly name: string; readonly command: ChildProcess.StandardCommand }) {
                const [session, data, owner] = yield* Effect.all([engine.session.id(), Config.String('CLAUDE_PLUGIN_DATA'), parent]);
                const reserve = Effect.map(provide(DetachedProcess.reserve(path.join(data, DIRECTORY))), ({ folder }) => Starting.make({ key, name, session, owner, loadId, folder }));
                const closed = Effect.map(Ref.get(ending), Option.contains(session));
                const open = Effect.flatMap(closed, (ended) => (ended ? Effect.interrupt : Effect.void));
                const launch = Effect.fnUntraced(function* (pending: typeof Starting.Type) {
                    yield* write(pending, Option.isNone);
                    yield* open;
                    const process = yield* provide(DetachedProcess.start(command, pending));
                    yield* open;
                    return yield* Effect.tap(promote(pending, process), open);
                });
                const abandon = Effect.fnUntraced(function* (pending: typeof Starting.Type, interrupted: boolean) {
                    const cancelled = yield* provide(DetachedProcess.cancel(pending));
                    const ended = yield* closed;
                    const resume = visit((current) => (sameLaunch(pending, current) && (ended || current.cleanup !== undefined || (!interrupted && !('pid' in current))) ? finish(current, STOP, engine.process.run) : Effect.succeedNone));
                    yield* cancelled
                        ? forget(pending)
                        : resume(keyOf(pending)).pipe(
                              Effect.asVoid,
                              Effect.catchReason('ModError', 'Conflict', () => Effect.void),
                          );
                });
                return yield* Effect.acquireUseRelease(reserve, launch, (pending, exit) => (Exit.isFailure(exit) ? abandon(pending, Exit.hasInterrupts(exit)) : Effect.void));
            }),
            find: (key: string) => Effect.flatMap(sessionKey(key), visible),
            claim: (child: Child) => Effect.flatMap(parent, (owner) => write(Child.make({ ...child, owner, loadId }), owns(child))),
            wait: (child: Child, quiet?: Duration.Duration) => provide(child.wait(quiet)),
            kill: (child: Child, signal: ChildProcess.Signal) =>
                get(keyOf(child)).pipe(
                    Effect.filterOrFail(owns(child), () => conflict(keyOf(child))),
                    Effect.andThen(provide(child.signal(signal))),
                ),
            release: (child: Child) => Effect.asVoid(finish(child, Cleanup.cases.Release.make({}))),
            stop: (target: Child | string, options?: Pick<ChildProcess.KillOptions, 'forceKillAfter'>) => {
                const cleanup = UndefinedOr.map(options?.forceKillAfter, (value) => Cleanup.cases.Stop.make({ forceKillAfter: Duration.fromInputUnsafe(value) })) ?? STOP;
                return typeof target === 'string'
                    ? Effect.flatMap(
                          sessionKey(target),
                          visit((record) => finish(record, cleanup)),
                      )
                    : finish(target, cleanup);
            },
            stopSession: (matches: (key: string) => boolean = Function.constTrue) => Effect.flatMap(engine.session.id(), (session) => end(session, matches)),
            reconcile,
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(ProcessTable.layer));
}

// --- [VALUES] --------------------------------------------------------------------------

const DIRECTORY = 'detached';
const STOP = Cleanup.cases.Stop.make({});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeUnknownEffect(Schema.toCodecJson(Stored));
const same = Schema.toEquivalence(Stored);
const sameLaunch = Schema.toEquivalence(Launch);

const keyOf = ({ session, key }: Pick<Child, 'key' | 'session'>) => `${DIRECTORY}/${session}/${key}`;
const conflict = (owner: string) => ModError.of({ _tag: 'Conflict', owner }, owner);
const owns = (child: Child) => Option.exists<typeof Stored.Type>((record) => record.cleanup === undefined && same(child, record));

// --- [EXPORTS] -------------------------------------------------------------------------

export { DetachedProcesses };
