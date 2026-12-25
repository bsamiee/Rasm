import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { runBenchmarks } from '@rasm/bench/run-benchmarks';
import { run } from '@rasm/process/child/run';
import { Effect } from 'effect';
import { suites } from '#/suites';

// --- [VALUES] --------------------------------------------------------------------------

const modes = ['profile'] as const;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

(import.meta.main ? runMain : undefined)?.(runBenchmarks({ project: import.meta.dirname, ecosystem: 'shell', modes, suites, prepare: (tree) => run(['uv', 'sync', '--locked', '--all-packages'], { cwd: tree }) }).pipe(Effect.provide(layer)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { modes };
