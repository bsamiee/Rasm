import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { runBenchmarks } from '@rasm/bench/run-benchmarks';
import { Effect } from 'effect';
import { suites } from '#/suites';

// --- [VALUES] --------------------------------------------------------------------------

const modes = [] as const;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

(import.meta.main ? runMain : undefined)?.(runBenchmarks({ project: import.meta.dirname, ecosystem: 'adobe', modes, suites }).pipe(Effect.provide(layer)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { modes };
