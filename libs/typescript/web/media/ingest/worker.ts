import { Context, type Duration, Effect, Layer, Predicate, Schema, Scope, Stream } from 'effect';
import { RpcClient, type RpcClientError } from 'effect/rpc';
import { MediaAsset } from '#/asset';
import { WebMediaError } from '#/errors';
import type { MediaConversion } from '#/ingest/media-conversion';
import { IngestRpcs } from '#/ingest/rpcs';
import { typedFile } from '#/ingest/typed-file';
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
            ingest: Effect.fnUntraced(function* (source: File, { renderModel, poster, ...options }: Omit<Parameters<Effect.Success<typeof connection>['ingest']>[0], 'file'> & { readonly renderModel?: ((file: File) => Effect.Effect<Blob, WebMediaError>) | undefined }) {
                const file = renderModel === undefined ? source : typedFile(source);
                const still = renderModel !== undefined && isModel(file.type) && (poster === undefined || Predicate.isNumber(poster)) ? yield* renderModel(file) : poster;
                return yield* call(file, ({ ingest }) => ingest({ ...options, file, poster: still }));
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const isModel = Schema.is(MediaAsset.cases.model.fields.mime);

// --- [EXPORTS] -------------------------------------------------------------------------

export { IngestWorker };
