import { join } from 'node:path';
import { chdir } from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { createProjectGraphAsync } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { BenchCli } from '@rasm/testing/bench/cli';
import { ProbeFixture } from '@rasm/testing/nx/probe';
import { Effect, Struct } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { suites } from '#/suites';

// --- [COMPOSITION] ---------------------------------------------------------------------

runMain(
    BenchCli.run({
        name: 'nx-bench',
        description: 'Measure the Nx graph, cache, batch executors, and conformance rules of this workspace',
        ecosystem: 'nx',
        project: import.meta.dirname,
        suites: Struct.keys(suites),
        modes: { default: 'gated', update: 'update', profile: 'diagnostic', smoke: 'diagnostic' },
        measure: Effect.fnUntraced(function* ({ workspace, suite, mode }) {
            yield* Effect.sync(() => chdir(workspace));
            const graph = yield* Effect.tryPromise({ try: () => createProjectGraphAsync({ exitOnError: false }), catch: NxError.from({ _tag: 'Refused', detail: 'could not construct the project graph' }, workspace) });
            return yield* suites[suite]({ workspace, graph, nxJson: readNxJson(workspace), probes: yield* ProbeFixture.select(graph), mode, profiles: join(workspace, '.artifacts/bench/nx/profiles') });
        }),
    }).pipe(Effect.provide(layer)),
);
