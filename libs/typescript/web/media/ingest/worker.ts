import { Array, Context, type Duration, Effect, Layer, Scope, Stream } from 'effect';
import { RpcClient, type RpcClientError } from 'effect/rpc';
import { MediaAsset } from '#/asset';
import { WebMediaError } from '#/errors';
import type { MediaConversion } from '#/ingest/media-conversion';
import { IngestRpcs } from '#/ingest/rpcs';
import { workerPlatform } from '#/ingest/worker-platform';

// --- [TYPES] ---------------------------------------------------------------------------

class IngestWorker extends Context.Service<IngestWorker>()('@rasm/web-media/ingest/worker/IngestWorker', {
    make: Effect.fnUntraced(function* ({
        maxWorkers = 1,
        timeToLive = '30 seconds',
        spawn = () => new Worker(new URL('./runner.worker.js', import.meta.url), { type: 'module' }),
    }: { readonly maxWorkers?: number | undefined; readonly timeToLive?: Duration.Input | undefined; readonly spawn?: Parameters<typeof workerPlatform>[0] | undefined } = {}) {
        const connection = yield* RpcClient.layerProtocolWorker({ minSize: 0, maxSize: maxWorkers, timeToLive }).pipe(
            Layer.provide(workerPlatform(spawn)),
            Layer.build,
            Effect.flatMap((protocol) => Effect.provideContext(RpcClient.make(IngestRpcs), protocol)),
            Effect.orDie,
            Scope.provide(yield* Effect.scope),
            Effect.cached,
        );
        const workerLost = (file: File) => WebMediaError.from({ _tag: 'Unavailable' }, file.name);
        const call = <A>(file: File, send: (client: Effect.Success<typeof connection>) => Effect.Effect<A, WebMediaError | RpcClientError.RpcClientError>) => Effect.flatMap(connection, send).pipe(Effect.catchTag('RpcClientError', workerLost(file)));
        return {
            ingest: Effect.fnUntraced(function* (file: File, { renderModel, ...options }: Omit<Parameters<Effect.Success<typeof connection>['ingest']>[0], 'file'> & { readonly renderModel?: ((file: File) => Effect.Effect<Blob, WebMediaError>) | undefined }) {
                const send = (source: File, poster = options.poster) => call(source, ({ ingest }) => ingest({ ...options, file: source, poster }));
                const ingestion = yield* send(file);
                return renderModel !== undefined && MediaAsset.guards.model(ingestion.asset) && Array.isReadonlyArrayEmpty(ingestion.asset.poster) ? yield* send(ingestion.file, yield* renderModel(ingestion.file)) : ingestion;
            }),
            convert: (file: File, conversion: MediaConversion) =>
                Effect.map(connection, ({ convert }) => convert({ file, conversion })).pipe(
                    Stream.unwrap,
                    Stream.catchTag('RpcClientError', (cause) => Stream.fail(workerLost(file)(cause))),
                ),
            readMetadata: (file: File) => call(file, ({ readMetadata }) => readMetadata({ file })),
            stripMetadata: (file: File) => call(file, ({ stripMetadata }) => stripMetadata({ file })),
            writeMetadata: (file: File, tags: Parameters<Effect.Success<typeof connection>['writeMetadata']>[0]['tags']) => call(file, ({ writeMetadata }) => writeMetadata({ file, tags })),
        };
    }),
}) {
    static readonly layer = (options?: Parameters<typeof IngestWorker.make>[0]) => Layer.effect(this, this.make(options));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { IngestWorker };
