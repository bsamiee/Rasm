import { layer } from '@effect/platform-browser/BrowserWorker';
import { Array, Context, Effect, Layer, Schema } from 'effect';
import { Rpc, RpcClient, RpcGroup } from 'effect/rpc';
import { Transferable } from 'effect/workers';
import { MediaAsset } from '#/asset';
import { MediaError } from '#/errors';
import type { probe } from '#/ingest/probe';
import { Rendition } from '#/rendition';

// --- [MODELS] --------------------------------------------------------------------------

const Rpcs = RpcGroup.make(
    Rpc.make('probe', {
        payload: { file: Schema.File.pipe(Transferable.schema(Array.empty)), ladder: Rendition.Ladder, concurrency: Schema.Union([Schema.Int.check(Schema.isGreaterThan(0)), Schema.Literal('unbounded')]), buckets: Schema.Int.check(Schema.isGreaterThan(0)) },
        success: Schema.Struct({ asset: MediaAsset, encoded: Schema.Array(Schema.Struct({ rendition: Rendition, blob: Schema.instanceOf(Blob).pipe(Transferable.schema(Array.empty)) })) }),
        error: MediaError,
    }),
);

// --- [SERVICES] ------------------------------------------------------------------------

class IngestWorker extends Context.Service<IngestWorker>()('@rasm/web-media/ingest/worker/IngestWorker', {
    make: Effect.gen(function* () {
        const client = yield* RpcClient.make(Rpcs);
        return { probe: (...[file, options]: Parameters<typeof probe>) => client.probe({ file, ...options }).pipe(Effect.catchTag('RpcClientError', MediaError.from({ _tag: 'Unavailable' }, file.name))) };
    }),
}) {
    static readonly Rpcs = Rpcs;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const ingestWorkerLayer = Layer.effect(IngestWorker, IngestWorker.make).pipe(
    Layer.provide(RpcClient.layerProtocolWorker({ size: 1 })),
    Layer.provide(
        Layer.unwrap(
            Effect.acquireRelease(
                Effect.sync(() => new Set<Worker>()),
                (spawned) => Effect.sync(() => spawned.forEach((worker) => worker.terminate())),
            ).pipe(
                Effect.map((spawned) =>
                    layer(() => {
                        const worker = new Worker(new URL('./runner.worker.js', import.meta.url), { type: 'module' });
                        spawned.add(worker);
                        return worker;
                    }),
                ),
            ),
        ),
    ),
    Layer.orDie,
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { IngestWorker, ingestWorkerLayer };
