import { once } from 'node:events';
import { Worker } from 'node:worker_threads';
import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const decodeMessage = Schema.decodeUnknownSync(Schema.Tuple([Schema.Struct({ overriddenDuration: Schema.Finite.check(Schema.isGreaterThan(0)), exported: Schema.Array(Schema.String) })]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const coldLoad = async (specifier: string) => {
    await using worker = new Worker(new URL('./cold-load.worker.ts', import.meta.url), { workerData: specifier, execArgv: [] });
    return decodeMessage(await once(worker, 'message'))[0];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { coldLoad };
