import { once } from 'node:events';
import { Worker } from 'node:worker_threads';
import { Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMessage = Schema.decodeUnknownSync(Schema.Tuple([Schema.Struct({ overriddenDuration: Schema.Finite.check(Schema.isGreaterThan(0)), exported: Schema.Array(Schema.String) })]));

const coldImport = async (specifier: string) => {
    await using worker = new Worker(new URL('./cold-import.worker.ts', import.meta.url), { workerData: specifier, execArgv: [] });
    return decodeMessage(await once(worker, 'message'))[0];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { coldImport };
