import { join } from 'node:path';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { createProjectGraphAsync } from '@nx/devkit';
import { readNxJsonFromDisk, resetWorkspaceContext, setWorkspaceRoot } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { BenchCli } from '@rasm/testing/bench/cli';
import { ProbeFixture } from '@rasm/testing/nx/probe';
import { Effect, Struct } from 'effect';
import { suites } from '#/suites';

// --- [COMPOSITION] ---------------------------------------------------------------------

runMain(
    BenchCli.run({
        name: 'nx-bench',
        description: 'Measure the Nx graph, affected, sync, cache, batch executors, conformance rules, scaling, and hk lanes',
        ecosystem: 'nx',
        project: import.meta.dirname,
        suites: Struct.keys(suites),
        modes: { default: 'gated', update: 'update', profile: 'diagnostic', smoke: 'diagnostic' },
        measure: Effect.fnUntraced(function* ({ workspace, suite, mode, paired }) {
            const loadGraph = Effect.gen(function* () {
                setWorkspaceRoot(workspace);
                resetWorkspaceContext();
                const graph = yield* Effect.tryPromise({
                    try: () => createProjectGraphAsync({ exitOnError: false }),
                    catch: NxError.from({ _tag: 'Refused', detail: 'could not construct the project graph' }, workspace),
                });
                return { graph, probes: yield* ProbeFixture.select(graph) };
            });
            return yield* suites[suite]({
                workspace,
                mode,
                paired,
                nxJson: readNxJsonFromDisk(workspace),
                profiles: join(workspace, '.artifacts/bench/nx/profiles'),
                loadGraph,
            });
        }),
    }).pipe(Effect.provide(layer)),
);
