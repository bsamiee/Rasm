import { join } from 'node:path';
import { Catalog } from '@rasm/database/catalog';
import { Column } from '@rasm/database/column';
import { SqliteNode } from '@rasm/database/sqlite-node';
import { Table } from '@rasm/database/table';
import { Array, Context, Effect, Layer, Option, Record, Redacted, Ref, Schema, Stream, Struct, TxRef, TxSubscriptionRef } from 'effect';
import { Jwk } from 'effect/jose';
import { SqlClient } from 'effect/sql';
import { HandlesApi } from '#/handles';

// --- [MODELS] --------------------------------------------------------------------------

class HandleRecord extends Schema.Opaque<HandleRecord>()(
    Schema.Struct({
        state: Schema.Record(Schema.String, Schema.Json),
        dropped: Schema.Natural,
        notices: Schema.Array(HandlesApi.Notice),
        handed: Schema.Array(HandlesApi.Notice),
        rows: HandlesApi.Rows,
        calls: Schema.Natural,
        running: Schema.Array(Schema.Struct({ call: Schema.Natural, tool: Schema.String })),
    }),
) {}
const tables = {
    servers: Table.make('servers', { scheme: Schema.String, sequence: Schema.Natural, secret: Schema.fromJsonString(Jwk.SecretJwk) }, { key: ['scheme'], withoutRowid: true }),
    handles: Table.make('handles', { handle: Column.Uuid, body: Schema.fromJsonString(HandleRecord) }, { key: ['handle'], withoutRowid: true, retired: ['touched'] }),
};
const catalog = Catalog.make({ tables: [tables.servers, tables.handles] });

// --- [SERVICES] ------------------------------------------------------------------------

class HandleStore {
    static readonly Record = HandleRecord;
    static readonly open = Effect.fnUntraced(function* ({ scheme, folder }: { readonly scheme: string; readonly folder: string | undefined }) {
        const context = yield* Catalog.layer(catalog, SqliteNode.layer({ filename: folder === undefined ? ':memory:' : join(folder, 'handles.sqlite') })).pipe(Layer.build);
        const [server, entries] = yield* Effect.provideContext(Effect.all([Table.get(tables.servers, { scheme }), Table.select(tables.handles)]), context);
        const secret = yield* Option.match(server, { onNone: () => Jwk.generateSecret('dir'), onSome: (row) => Effect.succeed(Redacted.make(row.secret)) });
        const sequence = Option.match(server, { onNone: () => 0, onSome: Struct.get('sequence') });
        yield* Effect.provideContext(Table.upsert(tables.servers, [{ scheme, sequence, secret: Redacted.value(secret) }]), context);
        return new HandleStore({ context, scheme, secret, sequence, entries });
    });

    readonly #context: Context.Context<Layer.Success<ReturnType<typeof SqliteNode.layer>>>;
    readonly #scheme: string;
    readonly secret: Redacted.Redacted<Jwk.SecretJwk>;
    readonly sequence: number;
    readonly entries: readonly (typeof tables.handles.schema.Type)[];

    private constructor({
        context,
        scheme,
        secret,
        sequence,
        entries,
    }: {
        readonly context: Context.Context<Layer.Success<ReturnType<typeof SqliteNode.layer>>>;
        readonly scheme: string;
        readonly secret: Redacted.Redacted<Jwk.SecretJwk>;
        readonly sequence: number;
        readonly entries: readonly (typeof tables.handles.schema.Type)[];
    }) {
        this.#context = context;
        this.#scheme = scheme;
        this.secret = secret;
        this.sequence = sequence;
        this.entries = entries;
    }

    sync<Slot>({
        live,
        sequence,
        unchanged,
        encode,
    }: {
        readonly live: TxSubscriptionRef.TxSubscriptionRef<Record.ReadonlyRecord<string, TxSubscriptionRef.TxSubscriptionRef<Slot>>>;
        readonly sequence: TxRef.TxRef<number>;
        readonly unchanged: (before: Slot | undefined, next: Slot) => boolean;
        readonly encode: (slot: Slot) => Effect.Effect<HandleRecord>;
    }) {
        const snapshot = Effect.tx(
            Effect.gen(function* () {
                const [at, rows] = yield* Effect.all([TxRef.get(sequence), TxSubscriptionRef.get(live)]);
                return { at, slots: yield* Effect.all(Record.map(rows, TxSubscriptionRef.get)) };
            }),
        );
        return Effect.gen({ self: this }, function* () {
            const baseline = yield* Ref.make((yield* snapshot).slots);
            const flush = (whole: boolean) =>
                Effect.gen({ self: this }, function* () {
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
                        ...(Array.isReadonlyArrayNonEmpty(upserts) ? [Table.upsert(tables.servers, [{ scheme: this.#scheme, sequence: at, secret: Redacted.value(this.secret) }]), Table.upsert(tables.handles, upserts)] : []),
                        ...(Array.isReadonlyArrayNonEmpty(removals) ? [Table.remove(tables.handles, { handle: removals })] : []),
                    ];
                    if (Array.isReadonlyArrayNonEmpty(statements)) {
                        yield* Context.get(this.#context, SqlClient.SqlClient).withTransaction(Effect.all(statements));
                    }
                    yield* Ref.set(baseline, slots);
                }).pipe(
                    Effect.provideContext(this.#context),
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
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HandleStore };
