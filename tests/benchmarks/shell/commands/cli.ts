import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { runBenchmarks } from '@rasm/bench/runner';
import { run } from '@rasm/process/child/run';
import { Effect } from 'effect';
import { suites } from '#/suites';

// --- [CONSTANTS] -----------------------------------------------------------------------

const modes = ['smoke', 'profile'] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(runBenchmarks({ project: import.meta.dirname, ecosystem: 'shell', modes, suites, prepare: (tree) => run(['uv', 'sync', '--locked', '--offline'], { cwd: tree }) }).pipe(Effect.provide(layer)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { modes };
