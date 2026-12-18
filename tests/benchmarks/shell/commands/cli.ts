import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { runBenchmarks } from '@rasm/bench/runner';
import { Effect } from 'effect';
import { suites } from '#/suites';

// --- [CONSTANTS] -----------------------------------------------------------------------

const modes = { default: 'gated', update: 'update', profile: 'diagnostic', smoke: 'diagnostic' } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(runBenchmarks({ project: import.meta.dirname, ecosystem: 'shell', modes, suites, install: ['uv', 'sync', '--locked', '--offline'] }).pipe(Effect.provide(layer)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { modes };
