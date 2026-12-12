import { join } from 'node:path';
import { Catalog } from '@rasm/database/catalog';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Column } from '@rasm/database/schema/column';
import { Table } from '@rasm/database/schema/table';
import { Array, Context, Effect, type FileSystem, Layer, Option, Record, Redacted, Ref, Schema, Stream, Struct, TxRef, TxSubscriptionRef } from 'effect';
import type { SecureRandom } from 'effect/crypto';
import { Jwk } from 'effect/jose';
import { SqlClient } from 'effect/sql';
import { Server } from '#/server';

// --- [MODELS] --------------------------------------------------------------------------

const tables = {
    servers: Table.make('servers', { scheme: Schema.String, sequence: Schema.Natural, secret: Schema.fromJsonString(Jwk.SecretJwk) }, { key: ['scheme'], withoutRowid: true }),
    handles: Table.make('handles', { handle: Column.Uuid, body: Schema.fromJsonString(Server.HandleStore.Record) }, { key: ['handle'], withoutRowid: true, retired: ['touched'] }),
};
const catalog = Catalog.make({ tables: [tables.servers, tables.handles] });

// --- [SERVICES] ------------------------------------------------------------------------

const HandleStore = {
    layer: Layer.effect(
        Server.HandleStore,
        Effect.context<FileSystem.FileSystem | SecureRandom.SecureRandom>().pipe(
            Effect.map((services) => ({
                open: Effect.fnUntraced(
                    function* ({ scheme, folder }: { readonly scheme: string; readonly folder: string | undefined }) {
                        const context = yield* Catalog.layer(catalog, SqliteNode.layer({ filename: folder === undefined ? ':memory:' : join(folder, 'handles.sqlite') })).pipe(Layer.build);
                        const [server, entries] = yield* Effect.provideContext(Effect.all([Table.get(tables.servers, { scheme }), Table.select(tables.handles)]), context);
                        const secret = yield* Option.match(server, { onNone: () => Jwk.generateSecret('dir'), onSome: (row) => Effect.succeed(Redacted.make(row.secret)) });
                        const sequence = Option.match(server, { onNone: () => 0, onSome: Struct.get('sequence') });
                        yield* Effect.provideContext(Table.upsert(tables.servers, [{ scheme, sequence, secret: Redacted.value(secret) }]), context);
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
                                readonly encode: (slot: Slot) => Effect.Effect<typeof Server.HandleStore.Record.Type>;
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
                                        function* (whole: boolean) {
                                            const [{ at, slots }, before] = yield* Effect.all([snapshot, Ref.get(baseline)]);
                                            const encoded = yield* Effect.all(
                                                Record.map(
                                                    Record.filter(slots, (slot, handle) => whole || !unchanged(before[handle], slot)),
                                                    encode,
                                                ),
                                            );
                                            const upserts = Record.collect(encoded, (handle, body) => ({ handle, body }));
                                            const removals = Array.filter(Record.keys(before), (handle) => !Record.has(slots, handle));
                                            const statements = [
                                                ...(Array.isReadonlyArrayNonEmpty(upserts) ? [Table.upsert(tables.servers, [{ scheme, sequence: at, secret: Redacted.value(secret) }]), Table.upsert(tables.handles, upserts)] : []),
                                                ...(Array.isReadonlyArrayNonEmpty(removals) ? [Table.remove(tables.handles, { handle: removals })] : []),
                                            ];
                                            if (Array.isReadonlyArrayNonEmpty(statements)) {
                                                yield* Context.get(context, SqlClient.SqlClient).withTransaction(Effect.all(statements));
                                            }
                                            yield* Ref.set(baseline, slots);
                                        },
                                        Effect.provideContext(context),
                                        Effect.catchCause((cause) => Effect.logWarning('handle store flush failed', cause)),
                                    );
                                    yield* Effect.addFinalizer(() => flush(true));
                                    yield* live.pipe(
                                        TxSubscriptionRef.changesStream,
                                        Stream.switchMap((rows) =>
                                            Stream.merge(
                                                Stream.make(rows),
                                                Stream.mergeAll(
                                                    Array.map(Record.values(rows), (row) => row.pipe(TxSubscriptionRef.changesStream, Stream.changesWith(unchanged))),
                                                    { concurrency: 'unbounded' },
                                                ),
                                            ),
                                        ),
                                        Stream.runForEach(() => flush(false)),
                                        Effect.forkScoped,
                                    );
                                });
                            },
                        };
                    },
                    Effect.provide(Layer.succeedContext(services)),
                ),
            })),
        ),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { HandleStore };
