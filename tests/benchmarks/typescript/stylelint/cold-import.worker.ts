import { parentPort, workerData } from 'node:worker_threads';

// --- [COMPOSITION] ---------------------------------------------------------------------

const started = performance.now();
const exported = await import(workerData).then(Object.keys);
const overriddenDuration = performance.now() - started;
parentPort?.postMessage({ overriddenDuration, exported });
