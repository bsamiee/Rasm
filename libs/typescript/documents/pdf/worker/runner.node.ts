import { Worker } from 'node:worker_threads';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeWorkerRunner';
import { Context, Effect, Layer } from 'effect';
import { RpcServer } from 'effect/rpc';
import { DocumentFile } from '#/document.node';
import { PdfError } from '#/errors';
import { RecognizerPaddle } from '#/ocr/paddle.node';
import { Recognizer } from '#/ocr/recognizer';
import { PdfWorker } from '#/worker/client';

// --- [OPERATIONS] ----------------------------------------------------------------------

const spawn = () => new Worker(new URL(import.meta.url));

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(
        PdfWorker.serve({
            path: (path, password) => DocumentFile.open(path, password).pipe(Effect.catchTag('PlatformError', PdfError.of({ _tag: 'Missing' }, path))),
            paddle: RecognizerPaddle,
            vision: (options) =>
                Layer.effect(
                    Recognizer,
                    Effect.tryPromise({ try: () => Promise.all([import('#/ocr/vision.node'), import('@rasm/darwin/frameworks/vision')]), catch: PdfError.of({ _tag: 'Unsupported', engine: 'vision' }, 'recognizer') }).pipe(
                        Effect.flatMap(([{ RecognizerVision }, { Vision }]) => Layer.build(RecognizerVision(options).pipe(Layer.provide(Vision.layer))).pipe(Effect.mapBoth({ onSuccess: Context.get(Recognizer), onFailure: PdfError.of({ _tag: 'Engine', engine: 'vision' }, 'recognizer') }))),
                    ),
                ),
        }).pipe(Layer.provide(RpcServer.layerProtocolWorkerRunner), Layer.provide(layer), Layer.launch),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { spawn };
