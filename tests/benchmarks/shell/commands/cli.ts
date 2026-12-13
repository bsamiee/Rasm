import { join } from 'node:path';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { BenchCli } from '@rasm/testing/bench/cli';
import { Effect } from 'effect';
import { suites } from '#/suites';

// --- [ENTRY] ---------------------------------------------------------------------------

runMain(
    BenchCli.run({
        name: 'commands-bench',
        description: 'Measure cold starts of published commands and hooks, and the CI planner over scaled Nx graphs',
        ecosystem: 'shell',
        project: import.meta.dirname,
        suites: ['startup', 'ci'],
        modes: { default: 'gated', update: 'update', profile: 'diagnostic', smoke: 'diagnostic' },
        thresholds: { alpha: 0.05 },
        measure: ({ workspace, suite, mode }) => suites[suite]({ workspace, mode, profiles: join(workspace, '.artifacts/bench/shell/profiles', suite) }),
    }).pipe(Effect.provide(layer)),
);
