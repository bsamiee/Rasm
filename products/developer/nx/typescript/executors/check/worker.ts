import { parentPort, workerData } from 'node:worker_threads';
import type { ExecutorContext, TaskGraph } from '@nx/devkit';
import { Predicate, Record, Result, Schema } from 'effect';
import { getExecutorInformation } from 'nx/src/command-line/run/executor-utils';

// --- [MODELS] --------------------------------------------------------------------------

const OxlintWorkerRequest = Schema.Struct({
    taskGraph: Schema.declare((value): value is TaskGraph => Predicate.hasProperty(value, 'tasks') && Predicate.hasProperty(value, 'roots')),
    inputs: Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Unknown)),
    context: Schema.declare((value): value is ExecutorContext => Predicate.hasProperty(value, 'root') && Predicate.hasProperty(value, 'projectsConfigurations')),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const port = parentPort ?? Result.getOrThrow(Result.fail(new Error('@nx/oxlint worker started without a parent message port')));
const { taskGraph, inputs, context } = Result.getOrThrow(Schema.decodeUnknownResult(OxlintWorkerRequest)(workerData));
const { batchImplementationFactory = Result.getOrThrow(Result.fail(new Error('@nx/oxlint declares no lint batchImplementation'))) } = getExecutorInformation('@nx/oxlint', 'lint', context.root, context.projectsConfigurations.projects);
const produced = await batchImplementationFactory()(taskGraph, inputs, {}, context);
port.postMessage(Symbol.asyncIterator in produced ? await Array.fromAsync(produced) : Record.collect(produced, (task, result) => ({ task, result })));
