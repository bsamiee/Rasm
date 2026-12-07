import { parentPort, workerData } from 'node:worker_threads';
import type { ExecutorContext, TaskGraph } from '@nx/devkit';
import type { BatchExecutorTaskResult } from '@nx/devkit/internal';
import { Predicate, type Record, Result, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type BatchLintExecutor = (taskGraph: TaskGraph, inputs: Record.ReadonlyRecord<string, Record<string, unknown>>, overrides: Record<string, unknown>, context: Pick<ExecutorContext, 'root'>) => AsyncIterable<BatchExecutorTaskResult>;

// --- [MODELS] --------------------------------------------------------------------------

const OxlintWorkerRequest = Schema.Struct({
    batchUrl: Schema.String,
    taskGraph: Schema.declare((value): value is TaskGraph => Predicate.isObject(value) && 'tasks' in value && 'roots' in value),
    inputs: Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Unknown)),
    root: Schema.String,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const port = parentPort ?? Result.getOrThrow(Result.fail(new Error('@nx/oxlint worker started without a parent message port')));
const { batchUrl, taskGraph, inputs, root } = Result.getOrThrow(Schema.decodeUnknownResult(OxlintWorkerRequest)(workerData));
const loadBatchLint = (url: string): Promise<{ readonly default?: BatchLintExecutor }> => import(url);
const loaded = await loadBatchLint(batchUrl);
const batchLint = Predicate.isFunction(loaded.default) ? loaded.default : Result.getOrThrow(Result.fail(new Error(`${batchUrl} exports no default batch lint executor`)));
port.postMessage(await Array.fromAsync(batchLint(taskGraph, inputs, {}, { root })));

// --- [EXPORTS] -------------------------------------------------------------------------

export type { BatchLintExecutor };
