import { join } from 'node:path';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { createProjectGraphAsync } from '@nx/devkit';
import { readNxJsonFromDisk, resetWorkspaceContext, setWorkspaceRoot } from '@nx/devkit/internal';
import { BenchCli } from '@rasm/bench/cli';
import { NxError } from '@rasm/nx/errors';
import { ProbeFixture } from '@rasm/testing-nx/probe';
import { Effect, Struct } from 'effect';
import { suites } from '#/suites';

// --- [CONSTANTS] -----------------------------------------------------------------------

const modes = { default: 'gated', update: 'update', profile: 'diagnostic', smoke: 'diagnostic' } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(
        BenchCli.make({
            project: import.meta.dirname,
            name: 'nx-bench',
            description: 'Measure the Nx graph, affected, sync, cache, batch executors, conformance rules, scaling, and hk lanes',
            ecosystem: 'nx',
            suites: Struct.keys(suites),
            modes,
            measure: ({ workspace, suite, mode, paired }) =>
                suites[suite]({
                    workspace,
                    mode,
                    paired,
                    nxJson: readNxJsonFromDisk(workspace),
                    profiles: join(workspace, '.artifacts/bench/nx/profiles'),
                    loadGraph: Effect.sync(() => setWorkspaceRoot(workspace)).pipe(
                        Effect.andThen(Effect.sync(resetWorkspaceContext)),
                        Effect.andThen(Effect.tryPromise({ try: () => createProjectGraphAsync({ exitOnError: false }), catch: NxError.from({ _tag: 'Refused', detail: 'could not construct the project graph' }, workspace) })),
                        Effect.flatMap((graph) => Effect.map(ProbeFixture.select(graph), (probes) => ({ graph, probes }))),
                    ),
                }),
        }).pipe(Effect.provide(layer)),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { modes };
