import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { BenchCli } from '@rasm/bench/cli';
import { Effect, Struct } from 'effect';
import { suites } from '#/suites';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Harness = BenchCli.make(import.meta, {
    name: 'commands-bench',
    description: 'Measure cold starts of published commands and agent hooks',
    ecosystem: 'shell',
    suites: Struct.keys(suites),
    modes: { default: 'gated', update: 'update', profile: 'diagnostic', smoke: 'diagnostic' },
    install: ['uv', 'sync', '--locked', '--offline'],
    measure: ({ workspace, suite, mode }) => suites[suite]({ workspace, mode, profiles: join(workspace, '.artifacts/bench/shell/profiles', suite) }),
})(Effect.provide(layer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Harness };
