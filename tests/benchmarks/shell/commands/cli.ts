import { join } from 'node:path';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { BenchCli } from '@rasm/testing/bench/cli';
import { Effect, Struct } from 'effect';
import { suites } from '#/suites';

// --- [ENTRY] ---------------------------------------------------------------------------

runMain(
    BenchCli.run({
        name: 'commands-bench',
        description: 'Measure cold starts of published commands and agent hooks',
        ecosystem: 'shell',
        project: import.meta.dirname,
        suites: Struct.keys(suites),
        modes: { default: 'gated', update: 'update', profile: 'diagnostic', smoke: 'diagnostic' },
        install: ['uv', 'sync', '--locked', '--offline'],
        measure: ({ workspace, suite, mode }) => suites[suite]({ workspace, mode, profiles: join(workspace, '.artifacts/bench/shell/profiles', suite) }),
    }).pipe(Effect.provide(layer)),
);
