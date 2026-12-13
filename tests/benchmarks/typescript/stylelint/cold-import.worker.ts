import { parentPort, workerData } from 'node:worker_threads';

// --- [COMPOSITION] ---------------------------------------------------------------------

const started = performance.now();
const loaded: object = await import(`${workerData}`);
parentPort?.postMessage({ overriddenDuration: performance.now() - started, exported: Object.keys(loaded).join(',') });
