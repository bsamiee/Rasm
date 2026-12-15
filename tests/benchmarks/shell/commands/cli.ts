import { join } from 'node:path';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { BenchCli } from '@rasm/bench/cli';
import { Effect, Struct } from 'effect';
import { suites } from '#/suites';

// --- [CONSTANTS] -----------------------------------------------------------------------

const modes = { default: 'gated', update: 'update', profile: 'diagnostic', smoke: 'diagnostic' } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(
        BenchCli.make({
            project: import.meta.dirname,
            name: 'commands-bench',
            description: 'Measure cold starts of published commands and agent hooks',
            ecosystem: 'shell',
            suites: Struct.keys(suites),
            modes,
            install: ['uv', 'sync', '--locked', '--offline'],
            measure: ({ workspace, suite, mode }) => suites[suite]({ workspace, mode, profiles: join(workspace, '.artifacts/bench/shell/profiles', suite) }),
        }).pipe(Effect.provide(layer)),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { modes };
