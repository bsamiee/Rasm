import { Worker } from 'node:worker_threads';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeWorkerRunner';
import { DocumentFile } from '#/document-file.node';
import { Paddle } from '#/ocr/paddle.node';
import { DocumentWorker } from '#/worker/document-worker';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Runner = { spawn: () => new Worker(new URL(import.meta.url)) } as const;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

if (import.meta.main) {
    runMain(DocumentWorker.serve({ runner: layer, path: DocumentFile.open, paddle: Paddle.layer }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Runner };
