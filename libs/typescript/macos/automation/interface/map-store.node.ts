import { join } from 'node:path';
import { Catalog } from '@rasm/database/catalog';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import type { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { Array, Context, Duration, Effect, Function, HashMap, Layer, Option, RcMap, Record, Result, Schema, SchemaGetter, SchemaIssue, Stream, Struct, SynchronizedRef } from 'effect';
import { SqlClient } from 'effect/sql';
import { Instance } from '#/application/instance';
import { AutomationClient } from '#/client';
import { InterfaceElement } from '#/interface/element';
import { InterfaceMap } from '#/interface/map.node';
import { InterfaceObservation } from '#/interface/observation';

// --- [TYPES] ---------------------------------------------------------------------------

type Watched = Pick<typeof Instance.Watched.Type, 'instance' | 'identifier' | 'language'>;
type Opened = Effect.Success<ReturnType<typeof open>>;
type Storage = Effect.Services<ReturnType<typeof read>> | typeof Engine.Writes.Identifier;

const Condition = InterfaceObservation.fields.conditions.value;
const Interned = Schema.Struct({ conditions: Schema.Array(Condition), ...Schema.Natural.pipe(Schema.Array, InterfaceMap.Entry.of).fields }).pipe(
    Schema.decodeTo(Schema.toType(InterfaceMap.Entry), {
        decode: SchemaGetter.transformEffect((interned, options) => {
            const { conditions, container, controls } = interned;
            const resolve = (atoms: readonly number[]) => Option.all(atoms.map((at) => Array.get(conditions, at)));
            return Option.all({
                scopes: Option.all(container.scopes.map((scope) => Option.map(resolve(scope.atoms), (atoms) => ({ ...scope, atoms })))),
                controls: Option.all(Record.map(controls, (control) => Option.match(control.presence, { onNone: () => Option.some({ ...control, presence: Option.none() }), onSome: (presence) => Option.map(Option.all(Record.map(presence, resolve)), (resolved) => ({ ...control, presence: Option.some(resolved) })) }))),
            }).pipe(
                Option.map(({ scopes, controls: resolved }) => ({ container: { ...container, scopes }, controls: resolved })),
                Effect.fromOption(() => new SchemaIssue.InvalidValue({ message: `condition index out of bounds (length ${conditions.length})` }, interned, options)),
            );
        }),
        encode: SchemaGetter.transform(({ container, controls }) => {
            const conditions = Array.dedupe([...container.scopes.flatMap(Struct.get('atoms')), ...Record.values(controls).flatMap(({ presence }) => Option.toArray(presence).flatMap(({ present, absent }) => [...present, ...absent]))]);
            const positions = HashMap.fromIterable(conditions.map((atom, at) => [atom, at] as const));
            const place = Array.map((atom: typeof Condition.Type) => HashMap.getUnsafe(positions, atom));
            return { conditions, container: { ...container, scopes: container.scopes.map((scope) => ({ ...scope, atoms: place(scope.atoms) })) }, controls: Record.map(controls, (control) => ({ ...control, presence: Option.map(control.presence, Struct.evolve({ present: place, absent: place })) })) };
        }),
    }),
);
const applications = Table.make('applications', { bundle: Schema.String, language: Schema.String, body: Schema.fromJsonString(InterfaceMap.Application) }, { key: ['bundle', 'language'], documents: { body: [] } });
const containers = Table.make('containers', { ...Struct.pick(applications.schema.fields, ['bundle', 'language']), locator: InterfaceElement.Locator, body: Schema.fromJsonString(Interned) }, { key: ['bundle', 'language', 'locator'], documents: { body: [] } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const sameEntry = Schema.toEquivalence(InterfaceMap.Entry);
const read = Effect.fn('InterfaceMapStore.read')(function* (bundle: string, language: string) {
    const [held, entries] = yield* Effect.annotateLogs(Effect.all([Table.get(applications, { bundle, language }), Table.select(containers, { bundle: [bundle], language: [language] })]), { bundle, language });
    return new InterfaceMap({ application: Option.match(held, { onNone: () => InterfaceMap.empty.application, onSome: Struct.get('body') }), containers: Record.fromIterableWith(entries, ({ locator, body }) => [locator, body]) });
});
const open = Effect.fn('InterfaceMapStore.open')(function* (bundle: string, language: string) {
    const [loaded, sql, services] = yield* Effect.all([read(bundle, language), SqlClient.SqlClient, Effect.context<Storage>()]);
    const state = yield* SynchronizedRef.make(loaded);
    const modify = <A>(step: (map: InterfaceMap) => readonly [A, InterfaceMap]) =>
        SynchronizedRef.modifyEffect(state, (map) => {
            const [value, next] = step(map);
            const changed = Record.filter(next.containers, (body, locator) => !Option.exists(Record.get(map.containers, locator), (held) => sameEntry(held, body)));
            const rows = Record.collect(changed, (locator, body) => ({ bundle, language, locator, body }));
            const writes = [...(next.application === map.application ? [] : [Table.upsert(applications, [{ bundle, language, body: next.application }])]), ...(Array.isReadonlyArrayNonEmpty(rows) ? [Table.upsert(containers, rows)] : [])];
            return (Array.isReadonlyArrayNonEmpty(writes) ? sql.withTransaction(Effect.all(writes)) : Effect.void).pipe(Effect.as([value, next] as const), Effect.provideContext(services));
        });
    return { present: SynchronizedRef.get(state), modify, update: (step: (map: InterfaceMap) => InterfaceMap) => modify((map) => [undefined, step(map)] as const) };
});
const make = Effect.fnUntraced(function* (user: Parameters<InterfaceMap['observe']>[1]) {
    const [server, scope, services] = yield* Effect.all([AutomationClient, Effect.scope, Effect.context<Storage>()]);
    const maps = yield* RcMap.make({ lookup: ({ identifier, language }: Pick<Watched, 'identifier' | 'language'>) => open(identifier, language) });
    const driven: RcMap.RcMap<Watched, Opened, Effect.Error<ReturnType<typeof open>>> = yield* RcMap.make({
        lookup: ({ instance, ...application }: Watched) => RcMap.get(maps, application).pipe(Effect.tap(Instance.exit(server.running, instance).pipe(Effect.andThen(RcMap.invalidate(driven, { instance, ...application })), Effect.forkIn(scope)))),
        idleTimeToLive: Duration.infinity,
    });
    const use = <A, E>({ instance, identifier, language }: Watched, step: (opened: Opened) => Effect.Effect<A, E>) => {
        const watched = { instance, identifier, language };
        return RcMap.get(driven, watched).pipe(Effect.tapError(Function.constant(RcMap.invalidate(driven, watched))), Effect.flatMap(step), Effect.scoped);
    };
    const observe = Effect.fnUntraced(function* (watched: Watched, seen: InterfaceObservation) {
        const changes = yield* use(watched, ({ modify }) => modify((map) => map.observe(seen, user)));
        const counts = Record.map(
            Array.groupBy(changes, ({ _tag }): string => _tag),
            Array.length,
        );
        yield* Array.isReadonlyArrayEmpty(changes) ? Effect.void : Effect.logDebug('interface map changed').pipe(Effect.annotateLogs({ container: seen.container, kind: seen.kind, new: changes.some(({ at }) => at === seen.container), ...counts }));
    });
    yield* server.observations.pipe(
        Stream.filterMap(({ instance, identifier, language, observation }) => (identifier === undefined ? Result.failVoid : Result.succeed({ watched: { instance, identifier, language }, observation }))),
        Stream.runForEach(({ watched, observation }) => observe(watched, observation).pipe(Effect.ignore({ log: 'Warn', message: 'interface map observation failed' }), Effect.annotateLogs(watched))),
        Effect.tapCause((cause) => Effect.logError('interface map observations ended', cause)),
        Effect.forkScoped,
    );
    return {
        use,
        read: Effect.fnUntraced(
            function* (bundle: string) {
                const rows = yield* Table.select(applications, { bundle: [bundle] });
                const present = Effect.fnUntraced(function* (language: string) {
                    const opened = yield* RcMap.getOption(maps, { identifier: bundle, language });
                    return yield* Option.match(opened, { onNone: () => read(bundle, language), onSome: Struct.get('present') });
                });
                return yield* Effect.all(Record.fromIterableWith(rows, ({ language }) => [language, present(language)]));
            },
            Effect.scoped,
            Effect.provideContext(services),
        ),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

class InterfaceMapStore extends Context.Service<InterfaceMapStore>()('@rasm/macos-automation/interface/map-store.node/InterfaceMapStore', { make }) {
    static readonly catalog = Catalog.make({ tables: [applications, containers] });
    static readonly layer = (folder: string, user: Parameters<InterfaceMap['observe']>[1]) => Layer.effect(InterfaceMapStore, make(user)).pipe(Layer.provide(Catalog.layer(InterfaceMapStore.catalog, SqliteNode.layer({ filename: join(folder, 'map.sqlite') }))));
    static readonly read = read;
    static readonly open = open;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceMapStore };
