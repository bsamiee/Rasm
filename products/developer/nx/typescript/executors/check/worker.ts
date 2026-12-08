import type { ExecutorContext, TaskGraph } from '@nx/devkit';
import { Cause, Effect, Predicate, Record, Schema } from 'effect';
import { getExecutorInformation } from 'nx/src/command-line/run/executor-utils';

// --- [MODELS] --------------------------------------------------------------------------

const OxlintWorkerRequest = Schema.Struct({
    taskGraph: Schema.declare((value): value is TaskGraph => Predicate.hasProperty(value, 'tasks') && Predicate.hasProperty(value, 'roots')),
    inputs: Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Unknown)),
    context: Schema.declare((value): value is ExecutorContext => Predicate.hasProperty(value, 'root') && Predicate.hasProperty(value, 'projectsConfigurations')),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const handle = Effect.fnUntraced(function* (request: unknown) {
    const { taskGraph, inputs, context } = yield* Schema.decodeUnknownEffect(OxlintWorkerRequest)(request);
    const { batchImplementationFactory } = getExecutorInformation('@nx/oxlint', 'lint', context.root, context.projectsConfigurations.projects);
    const batch = yield* Effect.mapError(Effect.fromNullishOr(batchImplementationFactory), () => new Cause.NoSuchElementError('@nx/oxlint declares no lint batchImplementation'));
    const produced = yield* Effect.promise(() => Promise.resolve(batch()(taskGraph, inputs, {}, context)));
    return { results: Symbol.asyncIterator in produced ? yield* Effect.promise(() => Array.fromAsync(produced)) : Record.collect(produced, (task, result) => ({ task, result })) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
