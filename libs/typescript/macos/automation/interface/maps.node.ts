import { join } from 'node:path';
import { Database } from '@rasm/database/database';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Table } from '@rasm/database/schema/table';
import type { SqlDialect } from '@rasm/database/sql-dialect';
import { Array, Context, Duration, Effect, HashMap, Layer, Option, Predicate, RcMap, Record, Result, Schema, SchemaGetter, SchemaIssue, Stream, Struct, SynchronizedRef } from 'effect';
import { SqlClient } from 'effect/sql';
import { Instance } from '#/application/instance';
import { AutomationClient } from '#/client';
import { InterfaceElement } from '#/interface/element';
import { InterfaceMap } from '#/interface/map';
import { InterfaceSnapshot } from '#/interface/snapshot';

// --- [TYPES] ---------------------------------------------------------------------------

type OpenMap = Effect.Success<ReturnType<typeof open>>;
type Storage = SqlDialect<'writes'> | SqlClient.SqlClient;
type Watched = Pick<typeof Instance.Watched.Type, 'instance' | 'identifier' | 'language'>;

const Condition = InterfaceSnapshot.fields.conditions.value;

const StoredEntry = Schema.Struct({ conditions: Schema.Array(Condition), ...Schema.Natural.pipe(Schema.Array, InterfaceMap.Entry.of).fields }).pipe(
    Schema.decodeTo(Schema.toType(InterfaceMap.Entry), {
        decode: SchemaGetter.transformEffect((stored, options) => {
            const { conditions, container, controls } = stored;
            const resolve = (indexes: readonly number[]) => Option.all(indexes.map((index) => Array.get(conditions, index)));
            return Option.all({
                readings: Option.all(container.readings.map((reading) => Option.map(resolve(reading.conditions), (resolved) => ({ ...reading, conditions: resolved })))),
                controls: Option.all(Record.map(controls, (control) => Option.match(control.presence, { onNone: () => Option.some({ ...control, presence: Option.none() }), onSome: (presence) => Option.map(Option.all(Record.map(presence, resolve)), (resolved) => ({ ...control, presence: Option.some(resolved) })) }))),
            }).pipe(
                Option.map(({ readings, controls: resolved }) => ({ container: { ...container, readings }, controls: resolved })),
                Effect.fromOption(() => new SchemaIssue.InvalidValue({ message: `condition index out of bounds (length ${conditions.length})` }, stored, options)),
            );
        }),
        encode: SchemaGetter.transform(({ container, controls }) => {
            const conditions = Array.dedupe([...container.readings.flatMap(Struct.get('conditions')), ...Record.values(controls).flatMap(({ presence }) => Option.toArray(presence).flatMap(({ present, absent }) => [...present, ...absent]))]);
            const positions = HashMap.fromIterable(conditions.map((condition, index) => [condition, index] as const));
            const toIndexes = Array.map((condition: typeof Condition.Type) => HashMap.getUnsafe(positions, condition));
            return { conditions, container: { ...container, readings: container.readings.map(Struct.evolve({ conditions: toIndexes })) }, controls: Record.map(controls, (control) => ({ ...control, presence: Option.map(control.presence, Struct.evolve({ present: toIndexes, absent: toIndexes })) })) };
        }),
    }),
);

const applications = Table.make('applications', { bundle: Schema.String, language: Schema.String, body: Schema.fromJsonString(InterfaceMap.Application) }, { key: ['bundle', 'language'], unreadable: 'delete' });
const containers = Table.make('containers', { ...Struct.pick(applications.schema.fields, ['bundle', 'language']), locator: InterfaceElement.Locator, body: Schema.fromJsonString(StoredEntry) }, { key: ['bundle', 'language', 'locator'], unreadable: 'delete' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const sameEntry = Schema.toEquivalence(InterfaceMap.Entry);

const read = Effect.fn('InterfaceMaps.read')(function* (bundle: string, language: string) {
    const [application, entries] = yield* Effect.annotateLogs(Effect.all([applications.get({ bundle, language }), containers.select({ bundle, language })]), { bundle, language });
    return new InterfaceMap({ application: Option.match(application, { onNone: () => InterfaceMap.empty.application, onSome: Struct.get('body') }), containers: Record.fromIterableWith(entries, ({ locator, body }) => [locator, body]) });
});

const open = Effect.fn('InterfaceMaps.open')(function* (bundle: string, language: string) {
    const [loaded, sql, services] = yield* Effect.all([read(bundle, language), SqlClient.SqlClient, Effect.context<Storage>()]);
    const state = yield* SynchronizedRef.make(loaded);
    const modify = <A>(change: (map: InterfaceMap) => Effect.Effect<readonly [A, InterfaceMap]>) =>
        SynchronizedRef.modifyEffect(
            state,
            Effect.fnUntraced(function* (map: InterfaceMap) {
                const [value, next] = yield* change(map);
                const changed = Record.filter(next.containers, (body, locator) => !Option.exists(Record.get(map.containers, locator), (prior) => sameEntry(prior, body)));
                const rows = Record.collect(changed, (locator, body) => ({ bundle, language, locator, body }));
                const isFirst = Record.isEmptyReadonlyRecord(map.containers) && Array.isReadonlyArrayNonEmpty(rows);
                const writes = [...(next.application === map.application && !isFirst ? [] : [applications.upsert([{ bundle, language, body: next.application }])]), ...(Array.isReadonlyArrayNonEmpty(rows) ? [containers.upsert(rows)] : [])];
                yield* Array.isReadonlyArrayNonEmpty(writes) ? sql.withTransaction(Effect.all(writes)).pipe(Effect.provideContext(services)) : Effect.void;
                return [value, next] as const;
            }),
        );
    return { get: SynchronizedRef.get(state), modify: <A>(change: (map: InterfaceMap) => readonly [A, InterfaceMap]) => modify((map) => Effect.succeed(change(map))), update: (change: (map: InterfaceMap) => Effect.Effect<InterfaceMap>) => modify((map) => Effect.map(change(map), (next) => [undefined, next] as const)) };
});

const make = Effect.fnUntraced(function* (policy?: Parameters<InterfaceMap['observe']>[2]) {
    const [client, scope, services] = yield* Effect.all([AutomationClient, Effect.scope, Effect.context<Storage>()]);
    const maps = yield* RcMap.make({ lookup: ({ identifier, language }: Pick<Watched, 'identifier' | 'language'>) => open(identifier, language) });
    const mapsByInstance: RcMap.RcMap<Watched, OpenMap, Effect.Error<ReturnType<typeof open>>> = yield* RcMap.make({
        lookup: ({ instance, ...application }: Watched) => {
            const retire = RcMap.invalidate(mapsByInstance, { instance, ...application });
            const departure = client.follow(instance).pipe(
                Stream.filter(Predicate.not(Option.exists(Instance.isRunning))),
                Stream.take(1),
                Stream.runForEach(() => retire),
            );
            return Effect.andThen(Effect.forkIn(departure, scope, { startImmediately: true }), RcMap.get(maps, application).pipe(Effect.tapError(() => retire)));
        },
        idleTimeToLive: Duration.infinity,
    });
    const use = <A, E>({ instance, identifier, language }: Watched, run: (opened: OpenMap) => Effect.Effect<A, E>) => RcMap.get(mapsByInstance, { instance, identifier, language }).pipe(Effect.flatMap(run), Effect.scoped);
    const observe = Effect.fnUntraced(function* (watched: Watched, snapshot: InterfaceSnapshot, user: typeof InterfaceSnapshot.User.Type) {
        const changes = yield* use(watched, ({ modify }) => modify((map) => map.observe(snapshot, user, policy)));
        const counts = Record.map(
            Array.groupBy(changes, ({ _tag }): string => _tag),
            Array.length,
        );
        yield* Array.isReadonlyArrayEmpty(changes) ? Effect.void : Effect.logDebug('interface map changed').pipe(Effect.annotateLogs({ container: snapshot.container, kind: snapshot.kind, new: changes.some(({ locator }) => locator === snapshot.container), ...counts }));
    });
    yield* client.observations.pipe(
        Stream.filterMap(({ instance, identifier, language, ...event }) => (identifier === undefined ? Result.failVoid : Result.succeed({ ...event, watched: { instance, identifier, language } }))),
        Stream.runForEach(({ watched, observation, user }) => observe(watched, observation, user).pipe(Effect.ignore({ log: 'Warn', message: 'interface map observation failed' }), Effect.annotateLogs(watched))),
        Effect.tapCause((cause) => Effect.logError('interface map observations ended', cause)),
        Effect.forkScoped,
    );
    return {
        use,
        read: Effect.fnUntraced(
            function* (bundle: string) {
                const rows = yield* applications.select({ bundle });
                const present = Effect.fnUntraced(function* (language: string) {
                    const opened = yield* RcMap.getOption(maps, { identifier: bundle, language });
                    return yield* Option.match(opened, { onNone: () => read(bundle, language), onSome: Struct.get('get') });
                });
                return yield* Effect.all(Record.fromIterableWith(rows, ({ language }) => [language, present(language)]));
            },
            Effect.scoped,
            Effect.provideContext(services),
        ),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

class InterfaceMaps extends Context.Service<InterfaceMaps>()('@rasm/macos-automation/interface/maps.node/InterfaceMaps', { make }) {
    static readonly database = Database.make({ tables: [applications, containers] });
    static readonly read = read;
    static readonly open = open;
    static readonly layerNoDeps = (options?: Parameters<typeof make>[0]) => Layer.effect(InterfaceMaps, make(options));
    static readonly layer = ({ folder, ...options }: { readonly folder: string } & Parameters<typeof make>[0]) => InterfaceMaps.layerNoDeps(options).pipe(Layer.provide(InterfaceMaps.database.layer(SqliteNode.layer({ filename: join(folder, 'map.sqlite') }))));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceMaps };
