import type { ExecutorContext, TaskGraph } from '@nx/devkit';
import { Cause, Effect, Option, Record } from 'effect';
import { getExecutorInformation } from 'nx/src/command-line/run/executor-utils';

// --- [COMPOSITION] ---------------------------------------------------------------------

const handle = Effect.fnUntraced(function* ({ taskGraph, inputs, context }: { readonly taskGraph: TaskGraph; readonly inputs: Record<string, Record<string, unknown>>; readonly context: ExecutorContext }) {
    const batchImplementationFactory = yield* Effect.fromOption(Option.fromUndefinedOr(getExecutorInformation('@nx/oxlint', 'lint', context.root, context.projectsConfigurations.projects).batchImplementationFactory), () => new Cause.NoSuchElementError('@nx/oxlint declares no lint batchImplementation'));
    const produced = yield* Effect.promise(() => Promise.resolve(batchImplementationFactory()(taskGraph, inputs, {}, context)));
    return { results: Symbol.asyncIterator in produced ? yield* Effect.promise(() => Array.fromAsync(produced)) : Record.collect(produced, (task, result) => ({ task, result })) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
