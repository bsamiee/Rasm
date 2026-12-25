import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { runBenchmarks } from '@rasm/bench/run-benchmarks';
import { NxError } from '@rasm/nx/errors';
import { Effect, Record, Schema } from 'effect';
import { suites } from '#/suites';

// --- [VALUES] --------------------------------------------------------------------------

const modes = ['profile'] as const;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

(import.meta.main ? runMain : undefined)?.(
    runBenchmarks({
        project: import.meta.dirname,
        ecosystem: 'nx',
        modes,
        suites: Record.map(suites, (measure, suite) => (context: Parameters<typeof measure>[0]) => Effect.mapError(measure(context), (error: Effect.Error<ReturnType<typeof measure>>) => (Schema.isSchemaError(error) ? NxError.undecodable(`${context.workspace} ${suite}`)(error) : error))),
    }).pipe(Effect.provide(layer)),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { modes };
