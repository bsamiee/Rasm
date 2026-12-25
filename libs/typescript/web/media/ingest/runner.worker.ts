import { runMain } from '@effect/platform-browser/BrowserRuntime';
import { layer } from '@effect/platform-browser/BrowserWorkerRunner';
import { Effect, Layer, Stream } from 'effect';
import { RpcServer } from 'effect/rpc';
import { WebMediaError } from '#/errors';
import { ingestFile } from '#/ingest/file';
import { FileMetadata } from '#/ingest/file-metadata';
import { IngestRpcs } from '#/ingest/protocol';
import { wasmEncoders } from '#/ingest/wasm-encoders';

// --- [COMPOSITION] ---------------------------------------------------------------------

const handlers = IngestRpcs.toLayer(
    Effect.map(FileMetadata, ({ read, strip, write }) => ({
        ingest: ({ file, ...options }) => ingestFile(file, options),
        convert: ({ file, conversion }) =>
            Effect.tryPromise({ try: () => import('#/ingest/convert-file'), catch: WebMediaError.from({ _tag: 'Unavailable' }, 'mediabunny') }).pipe(
                Effect.map(({ convertFile }) => convertFile(file, conversion)),
                Stream.unwrap,
            ),
        readMetadata: ({ file }) => read(file),
        stripMetadata: ({ file }) => strip(file),
        writeMetadata: ({ file, tags }) => write(file, tags),
    })),
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(RpcServer.layer(IngestRpcs, { disableFatalDefects: true }).pipe(Layer.provide([handlers.pipe(Layer.provide([FileMetadata.layer, wasmEncoders])), RpcServer.layerProtocolWorkerRunner]), Layer.provide(layer), Layer.launch), { teardown: () => globalThis.close() });
