import { Database } from '@rasm/database/database';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Table } from '@rasm/database/schema/table';
import { Array, Context, Effect, type FileSystem, Function, Layer, Option, Path, Record, Redacted, Ref, Schema, Stream, Struct, TxRef, TxSubscriptionRef } from 'effect';
import type { SecureRandom } from 'effect/crypto';
import { Jwk } from 'effect/jose';
import { SqlClient } from 'effect/sql';
import { ServerHandleStore } from '#/server';

// --- [TYPES] ---------------------------------------------------------------------------

const tables = {
    servers: Table.make('servers', { scheme: Schema.String, sequence: Schema.Natural, secret: Schema.fromJsonString(Jwk.SecretJwk) }, { key: ['scheme'], withoutRowid: true }),
    handles: Table.make('handles', { handle: Table.Uuid, body: Schema.fromJsonString(ServerHandleStore.Record) }, { key: ['handle'], withoutRowid: true, retired: ['touched'] }),
};
const database = Database.make({ tables: [tables.servers, tables.handles] });

// --- [COMPOSITION] ---------------------------------------------------------------------

const HandleStore = {
    layer: Layer.effect(
        ServerHandleStore,
        Effect.context<FileSystem.FileSystem | Path.Path | SecureRandom.SecureRandom>().pipe(
            Effect.map((services) => ({
                open: Effect.fnUntraced(function* ({ scheme, folder }: { readonly scheme: string; readonly folder: string | undefined }) {
                    const context = yield* database.layer(SqliteNode.layer({ filename: folder === undefined ? ':memory:' : (yield* Path.Path).join(folder, 'handles.sqlite') })).pipe(Layer.build);
                    const [server, entries] = yield* Effect.provideContext(Effect.all([tables.servers.get({ scheme }), tables.handles.select()]), context);
                    const secret = yield* Option.match(server, { onNone: () => Jwk.generateSecret('dir'), onSome: (row) => Effect.succeed(Redacted.make(row.secret)) });
                    const sequence = Option.match(server, { onNone: () => 0, onSome: Struct.get('sequence') });
                    yield* Effect.provideContext(tables.servers.upsert([{ scheme, sequence, secret: Redacted.value(secret) }]), context);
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
                                            ...(Array.isReadonlyArrayNonEmpty(upserts) ? [tables.servers.upsert([{ scheme, sequence: at, secret: Redacted.value(secret) }]), tables.handles.upsert(upserts)] : []),
                                            ...(Array.isReadonlyArrayNonEmpty(removals) ? [tables.handles.delete({ handle: removals })] : []),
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
