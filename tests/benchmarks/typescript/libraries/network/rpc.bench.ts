import { Duplex } from '@rasm/rpc/transport/duplex';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, type Cause, Effect, Layer, Queue, Record, Schema } from 'effect';
import { Rpc, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(1, 64);
const SERIALIZATIONS = { ndjson: RpcSerialization.layerNdjson, 'schema-binary': RpcSerialization.layerSchemaBinary() };

// --- [MODELS] --------------------------------------------------------------------------

const Artifacts = RpcGroup.make(Rpc.make('stat', { payload: { path: Schema.String, revision: Schema.Int }, success: Schema.Struct({ path: Schema.String, size: Schema.Int, digest: Schema.String }) }));
const Builds = RpcGroup.make(Rpc.make('notify', { payload: { stage: Schema.String }, success: Schema.Void }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const socket = (incoming: Queue.Queue<Uint8Array | string, Cause.Done>, outgoing: Queue.Queue<Uint8Array | string, Cause.Done>): Socket.Socket => {
    const write = (chunk: Uint8Array | string | Socket.CloseEvent) => (Socket.isCloseEvent(chunk) ? Queue.end(outgoing) : Queue.offer(outgoing, chunk)).pipe(Effect.asVoid);
    return Socket.make({
        reader: Effect.succeed({ pull: Queue.takeAll(incoming).pipe(Effect.mapError(() => Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code: 1000 }) }))), upgrade: Socket.SocketUpgradeError.unsupported }),
        writer: Effect.succeed({ write, writeAll: (chunks) => Effect.forEach(chunks, write, { discard: true }) }),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/rpc', () => {
    it.for(Record.toEntries(SERIALIZATIONS))('%s duplex request round trip over a socket pair', ([format, serialization], { bench, random }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(Layer.mergeAll(serialization, Artifacts.toLayer({ stat: ({ path, revision }) => Effect.succeed({ path, size: revision * 4096, digest: `sha256-${revision.toString(16).padStart(8, '0')}` }) }), Builds.toLayer({ notify: () => Effect.void })));
            const run = Effect.runPromiseWith(context);
            const [toServer, toClient] = yield* Effect.all([Queue.unbounded<Uint8Array | string, Cause.Done>(), Queue.unbounded<Uint8Array | string, Cause.Done>()]);
            const [{ client }] = yield* Effect.all([Duplex.connect(socket(toClient, toServer), { local: Builds, remote: Artifacts }), Duplex.connect(socket(toServer, toClient), { local: Artifacts, remote: Builds })]).pipe(Effect.provide(context));
            const rows = Array.map(SIZES, (count) => {
                const source = random.fork(`calls-${format}-${count}`);
                const requests = Array.makeBy(count, (revision) => ({ path: `/artifacts/component-${source.int(0, 999)}.tar`, revision }));
                return [
                    BenchmarkCase.async(bench, `duplex.client.stat ${count} concurrent calls`, {
                        work: () => run(Effect.forEach(requests, (request) => client.stat(request), { concurrency: 'unbounded' })),
                        validate: (replies) =>
                            assert.deepStrictEqual(
                                replies,
                                requests.map(({ path, revision }) => ({ path, size: revision * 4096, digest: `sha256-${revision.toString(16).padStart(8, '0')}` })),
                            ),
                    }),
                ];
            });
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
