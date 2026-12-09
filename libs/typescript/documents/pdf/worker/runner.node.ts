import { Worker } from 'node:worker_threads';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeWorkerRunner';
import { Layer } from 'effect';
import { RpcServer } from 'effect/rpc';
import { DocumentFile } from '#/document-file.node';
import { Paddle } from '#/ocr/paddle.node';
import { DocumentWorker } from '#/worker/document-worker';

// --- [OPERATIONS] ----------------------------------------------------------------------

const spawn = () => new Worker(new URL(import.meta.url));

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(
        DocumentWorker.serve({
            path: DocumentFile.open,
            paddle: Paddle.layer,
        }).pipe(Layer.provide(RpcServer.layerProtocolWorkerRunner), Layer.provide(layer), Layer.launch),
    );
}

const Runner = { spawn } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Runner };
