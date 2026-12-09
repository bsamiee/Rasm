import { runMain } from '@effect/platform-browser/BrowserRuntime';
import { layer } from '@effect/platform-browser/BrowserWorkerRunner';
import { Effect, Function, Layer } from 'effect';
import { RpcServer } from 'effect/rpc';
import { Document } from '#/document';
import { PaddleEngine } from '#/ocr/paddle-engine';
import { DocumentWorker } from '#/worker/document-worker';

// --- [COMPOSITION] ---------------------------------------------------------------------

runMain(
    DocumentWorker.serve({
        blob: (blob: Blob, password?: string) =>
            Document.stream({
                fileSize: () => blob.size,
                read: (memory, offset, length, position) => {
                    const bytes = new Uint8Array(new FileReaderSync().readAsArrayBuffer(blob.slice(position, position + length)));
                    memory.set(bytes, offset);
                    return bytes.length;
                },
                close: Function.constVoid,
            }).pipe(Effect.flatMap((stream) => Document.open(stream, password))),
        paddle: PaddleEngine.layerWeb,
    }).pipe(Layer.provide(RpcServer.layerProtocolWorkerRunner), Layer.provide(layer), Layer.launch, Effect.ensuring(Effect.sync(() => globalThis.close()))),
);
