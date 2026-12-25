import { Worker } from 'node:worker_threads';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeWorkerRunner';
import { Paddle } from '#/ocr/paddle.node';
import { openFile } from '#/open-file.node';
import { DocumentWorker } from '#/worker/document';

// --- [OPERATIONS] ----------------------------------------------------------------------

const NodeRunner = { spawn: () => new Worker(new URL(import.meta.url)) } as const;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

if (import.meta.main) {
    runMain(DocumentWorker.serve({ runner: layer, openPath: openFile, paddleLayer: Paddle.layer }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeRunner };
