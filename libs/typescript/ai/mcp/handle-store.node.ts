import { uptime } from 'node:os';
import { Catalog } from '@rasm/database/catalog';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Column } from '@rasm/database/schema/column';
import { Table } from '@rasm/database/schema/table';
import { Array, Clock, Context, Duration, Effect, type FileSystem, Function, Layer, Option, Path, Record, Redacted, Ref, Result, Schema, Stream, Struct, TxRef, TxSubscriptionRef } from 'effect';
import type { SecureRandom } from 'effect/crypto';
import { Jwk } from 'effect/jose';
import { SqlClient } from 'effect/sql';
import { ServerHandleStore } from '#/server';

// --- [TYPES] ---------------------------------------------------------------------------

const tables = {
    servers: Table.make('servers', { scheme: Schema.String, sequence: Schema.Natural, secret: Schema.fromJsonString(Jwk.SecretJwk) }, { key: ['scheme'], withoutRowid: true }),
    handles: Table.make('handles', { handle: Column.Uuid, body: Schema.fromJsonString(ServerHandleStore.Record) }, { key: ['handle'], withoutRowid: true, retired: ['touched'] }),
};
const catalog = Catalog.make({ tables: [tables.servers, tables.handles] });

// --- [COMPOSITION] ---------------------------------------------------------------------

const HandleStore = {
    layer: Layer.effect(
        ServerHandleStore,
        Effect.context<FileSystem.FileSystem | Path.Path | SecureRandom.SecureRandom>().pipe(
            Effect.map((services) => ({
                open: Effect.fnUntraced(function* ({ scheme, folder, retention }: { readonly scheme: string; readonly folder: string | undefined; readonly retention: Duration.Duration }) {
                    const context = yield* Catalog.layer(catalog, SqliteNode.layer({ filename: folder === undefined ? ':memory:' : (yield* Path.Path).join(folder, 'handles.sqlite') })).pipe(Layer.build);
                    const [server, stored, now] = yield* Effect.provideContext(Effect.all([Table.get(tables.servers, { scheme }), Table.select(tables.handles), Clock.currentTimeMillis]), context);
                    const since = now - retention.pipe(Duration.min(Duration.seconds(uptime())), Duration.toMillis);
                    const [entries, ended] = Array.partition(stored, (entry) => (entry.body.used > since ? Result.succeed(entry) : Result.fail(entry.handle)));
                    const secret = yield* Option.match(server, { onNone: () => Jwk.generateSecret('dir'), onSome: (row) => Effect.succeed(Redacted.make(row.secret)) });
                    const sequence = Option.match(server, { onNone: () => 0, onSome: Struct.get('sequence') });
                    yield* Effect.provideContext(Table.upsert(tables.servers, [{ scheme, sequence, secret: Redacted.value(secret) }]), context);
                    yield* Array.match(ended, { onEmpty: () => Effect.void, onNonEmpty: (handles) => Effect.provideContext(Table.remove(tables.handles, { handle: handles }), context) });
                    return {
                        secret,
                        sequence,
                        entries,
                        sync: <Slot>({
                            live,
                            sequence: counter,
                            unchanged,
                            encode,
                        }: {
                            readonly live: TxSubscriptionRef.TxSubscriptionRef<Record.ReadonlyRecord<string, TxSubscriptionRef.TxSubscriptionRef<Slot>>>;
                            readonly sequence: TxRef.TxRef<number>;
                            readonly unchanged: (before: Slot | undefined, next: Slot) => boolean;
                            readonly encode: (slot: Slot) => Effect.Effect<typeof ServerHandleStore.Record.Type>;
                        }) => {
                            const snapshot = Effect.tx(
                                Effect.gen(function* () {
                                    const [at, rows] = yield* Effect.all([TxRef.get(counter), TxSubscriptionRef.get(live)]);
                                    return { at, slots: yield* Effect.all(Record.map(rows, TxSubscriptionRef.get)) };
                                }),
                            );
                            return Effect.gen(function* () {
                                const baseline = yield* Ref.make((yield* snapshot).slots);
                                const flush = Effect.fnUntraced(
                                    function* (keep: (before: Slot | undefined, slot: Slot) => boolean) {
                                        const [{ at, slots }, before] = yield* Effect.all([snapshot, Ref.get(baseline)]);
                                        const encoded = yield* Effect.all(
                                            Record.map(
                                                Record.filter(slots, (slot, handle) => keep(before[handle], slot)),
                                                encode,
                                            ),
                                        );
                                        const upserts = Record.collect(encoded, (handle, body) => ({ handle, body }));
                                        const removals = Array.filter(Record.keys(before), (handle) => !Record.has(slots, handle));
                                        const statements = [
                                            ...(Array.isReadonlyArrayNonEmpty(upserts) ? [Table.upsert(tables.servers, [{ scheme, sequence: at, secret: Redacted.value(secret) }]), Table.upsert(tables.handles, upserts)] : []),
                                            ...(Array.isReadonlyArrayNonEmpty(removals) ? [Table.remove(tables.handles, { handle: removals })] : []),
                                        ];
                                        yield* Array.match(statements, { onEmpty: () => Effect.void, onNonEmpty: (held) => Context.get(context, SqlClient.SqlClient).withTransaction(Effect.all(held)) });
                                        yield* Ref.set(baseline, slots);
                                    },
                                    Effect.provideContext(context),
                                    Effect.catchCause((cause) => Effect.logWarning('handle store flush failed', cause)),
                                );
                                yield* Effect.addFinalizer(() => flush(Function.constTrue));
                                yield* live.pipe(
                                    TxSubscriptionRef.changesStream,
                                    Stream.switchMap((rows) =>
                                        Stream.merge(
                                            Stream.make(rows),
                                            Stream.mergeAll(
                                                Array.map(Record.values(rows), (row) => row.pipe(TxSubscriptionRef.changesStream, Stream.changesWith(unchanged), Stream.drop(1))),
                                                { concurrency: 'unbounded' },
                                            ),
                                        ),
                                    ),
                                    Stream.runForEach(() => flush((before, slot) => !unchanged(before, slot))),
                                    Effect.forkScoped,
                                );
                            });
                        },
                    };
                }, Effect.provideContext(services)),
            })),
        ),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { HandleStore };
