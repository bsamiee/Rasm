import { layer } from '@effect/platform-browser/BrowserWorker';
import { Context, type Duration, Effect, Layer, Stream } from 'effect';
import { RpcClient } from 'effect/rpc';
import { WebMediaError } from '#/errors';
import type { Conversion } from '#/ingest/conversion';
import type { ingestFile } from '#/ingest/file';
import { IngestRpcs } from '#/ingest/protocol';
import { WebMediaMetadata } from '#/metadata';

// --- [TYPES] ---------------------------------------------------------------------------

class IngestWorker extends Context.Service<IngestWorker>()('@rasm/web-media/ingest/worker/IngestWorker', {
    make: Effect.fnUntraced(function* ({ maxWorkers = 1, timeToLive = '30 seconds' }: { readonly maxWorkers?: number | undefined; readonly timeToLive?: Duration.Input | undefined } = {}) {
        const workers = yield* Effect.acquireRelease(
            Effect.sync(() => new Set<Worker>()),
            (spawned) => Effect.sync(() => spawned.forEach((worker) => worker.terminate())),
        );
        const protocol = yield* RpcClient.layerProtocolWorker({ minSize: 0, maxSize: maxWorkers, timeToLive }).pipe(
            Layer.provide(
                layer(() => {
                    const worker = new Worker(new URL('./runner.worker.js', import.meta.url), { type: 'module' });
                    workers.add(worker);
                    return worker;
                }),
            ),
            Layer.build,
            Effect.orDie,
        );
        const client = yield* RpcClient.make(IngestRpcs).pipe(Effect.provideContext(protocol));
        const lost = (file: File) => WebMediaError.from({ _tag: 'Unavailable' }, file.name);
        const readMetadata = (file: File) => client.readMetadata({ file }).pipe(Effect.catchTag('RpcClientError', lost(file)));
        return {
            ingest: Effect.fn('IngestWorker.ingest')(function* (file: File, { metadata = false, ...options }: Parameters<typeof ingestFile>[1] & { readonly metadata?: boolean | undefined }) {
                const { asset, encoded } = yield* client.ingest({ file, ...options }).pipe(Effect.catchTag('RpcClientError', lost(file)));
                return { asset: metadata ? { ...asset, metadata: WebMediaMetadata.make({ ...asset.metadata, ...(yield* readMetadata(file)) }) } : asset, encoded };
            }),
            convert: (file: File, conversion: Conversion) => client.convert({ file, conversion }).pipe(Stream.catchTag('RpcClientError', (cause) => Stream.fail(lost(file)(cause)))),
            readMetadata,
            stripMetadata: (file: File) => client.stripMetadata({ file }).pipe(Effect.catchTag('RpcClientError', lost(file))),
            writeMetadata: (file: File, tags: Parameters<typeof client.writeMetadata>[0]['tags']) => client.writeMetadata({ file, tags }).pipe(Effect.catchTag('RpcClientError', lost(file))),
        };
    }),
}) {
    static readonly layer = (options?: Parameters<typeof IngestWorker.make>[0]) => Layer.effect(this, this.make(options));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { IngestWorker };
