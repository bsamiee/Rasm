import { Worker } from 'node:worker_threads';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeWorkerRunner';
import { Effect, Layer } from 'effect';
import { RpcServer } from 'effect/rpc';
import { DocumentFile } from '#/document.node';
import { PdfError } from '#/errors';
import { RecognizerPaddle } from '#/ocr/paddle.node';
import { PdfWorker } from '#/worker/client';

// --- [OPERATIONS] ----------------------------------------------------------------------

const spawn = () => new Worker(new URL(import.meta.url));

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(
        PdfWorker.serve({
            path: (path, password) => DocumentFile.open(path, password).pipe(Effect.catchTag('PlatformError', PdfError.of({ _tag: 'Missing' }, path))),
            paddle: RecognizerPaddle,
        }).pipe(Layer.provide(RpcServer.layerProtocolWorkerRunner), Layer.provide(layer), Layer.launch),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { spawn };
