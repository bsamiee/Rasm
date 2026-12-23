import { parentPort, workerData } from 'node:worker_threads';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const started = performance.now();
const loaded: unknown = await import(String(workerData));
parentPort?.postMessage({ overriddenDuration: performance.now() - started, exported: Object.getOwnPropertyNames(loaded) });
