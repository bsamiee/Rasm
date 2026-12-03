import { IndexedDb, IndexedDbDatabase, type IndexedDbQueryBuilder, IndexedDbTable, IndexedDbVersion } from '@effect/platform-browser';
import { Array, Context, Effect, Layer, Order, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Query<A> = Effect.Effect<A, IndexedDbQueryBuilder.IndexedDbQueryError | IndexedDbDatabase.IndexedDbDatabaseError>;

// --- [MODELS] --------------------------------------------------------------------------

class Thumbnail extends Schema.Opaque<Thumbnail>()(Schema.Struct({ tabId: Schema.Int, url: Schema.String, image: Schema.instanceOf(Blob) })) {}

const table = IndexedDbTable.make({ name: 'thumbnails', schema: Thumbnail, keyPath: 'tabId' });
const database = IndexedDbDatabase.make(IndexedDbVersion.make(table), (transaction) => Effect.asVoid(transaction.createObjectStore(table.tableName)));

// --- [SERVICES] ------------------------------------------------------------------------

class Thumbnails extends Context.Service<
    Thumbnails,
    {
        readonly put: (thumbnail: Thumbnail) => Query<void>;
        readonly all: Query<ReadonlyMap<number, Thumbnail>>;
        readonly move: (from: number, to: number) => Query<void>;
        readonly drop: (tabId: number) => Query<void>;
        readonly relink: (open: readonly chrome.tabs.Tab[]) => Query<void>;
    }
>()('@rasm/varaq/thumbnails/store/Thumbnails') {
    static readonly layer: Layer.Layer<Thumbnails> = Layer.effect(
        Thumbnails,
        Effect.gen(function* () {
            const scope = yield* Effect.scope;
            const opened = yield* database.layer('varaq').pipe(
                Layer.provide(Layer.succeed(IndexedDb.IndexedDb, IndexedDb.make({ indexedDB: globalThis.indexedDB, IDBKeyRange: globalThis.IDBKeyRange }))),
                Layer.buildWithScope(scope),
                Effect.flatMap((context) => Effect.provideContext(database.getQueryBuilder, context)),
                Effect.map((builder) => ({ rows: builder.from(table.tableName), written: builder.withTransaction({ tables: [table.tableName], mode: 'readwrite' }) })),
                Effect.cached,
            );
            const drop = (tabId: number) => Effect.flatMap(opened, ({ rows }) => rows.delete().equals(tabId));
            return Thumbnails.of({
                put: (thumbnail) =>
                    opened.pipe(
                        Effect.flatMap(({ rows }) => rows.upsert(thumbnail)),
                        Effect.asVoid,
                    ),
                all: opened.pipe(
                    Effect.flatMap(({ rows }) => rows.select()),
                    Effect.map((thumbnails) => new Map(thumbnails.map((thumbnail) => [thumbnail.tabId, thumbnail]))),
                ),
                move: Effect.fnUntraced(function* (from: number, to: number) {
                    const { rows, written } = yield* opened;
                    yield* rows
                        .select()
                        .equals(from)
                        .pipe(Effect.flatMap(Effect.forEach(({ url, image }: Thumbnail) => rows.upsert(Thumbnail.make({ tabId: to, url, image })))), Effect.andThen(drop(from)), written);
                }),
                drop,
                relink: Effect.fnUntraced(function* (open: readonly chrome.tabs.Tab[]) {
                    const { rows, written } = yield* opened;
                    yield* rows.select().pipe(
                        Effect.map((thumbnails) => relinked(thumbnails, open)),
                        Effect.tap(({ stale }) => Effect.forEach(stale, drop, { discard: true })),
                        Effect.flatMap(({ moved }) => rows.upsertAll(moved)),
                        written,
                    );
                }),
            });
        }),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const relinked = (thumbnails: readonly Thumbnail[], open: readonly chrome.tabs.Tab[]) => {
    const tabs = new Set(open.map(({ id }) => id));
    const held = new Set(thumbnails.map(({ tabId }) => tabId));
    const stale = thumbnails.filter(({ tabId }) => !tabs.has(tabId));
    const free = Map.groupBy(
        open.toSorted(Order.Struct({ windowId: Order.Number, index: Order.Number })).flatMap(({ id, url }) => (id === undefined || held.has(id) ? [] : [{ id, url }])),
        ({ url }) => url,
    );
    const moved = Map.groupBy(stale, ({ url }) => url)
        .entries()
        .flatMap(([url, group]) => Array.zipWith(group, free.get(url) ?? [], ({ image }, { id }) => Thumbnail.make({ tabId: id, url, image })))
        .toArray();
    return { stale: stale.map(({ tabId }) => tabId), moved };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Thumbnail, Thumbnails };
