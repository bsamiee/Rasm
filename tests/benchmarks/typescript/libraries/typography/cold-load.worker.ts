import { parentPort, workerData } from 'node:worker_threads';
import { Record, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const specifier = Schema.decodeUnknownSync(Schema.String)(workerData);
const started = performance.now();
const loaded: unknown = await import(specifier);
const overriddenDuration = performance.now() - started;
parentPort?.postMessage({ overriddenDuration, exported: Record.keys(Schema.decodeUnknownSync(Schema.Record(Schema.String, Schema.Unknown))(loaded)) });
