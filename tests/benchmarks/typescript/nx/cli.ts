import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { createProjectFileMapUsingProjectGraph, createProjectGraphAsync } from '@nx/devkit';
import { readNxJsonFromDisk, resetWorkspaceContext, setWorkspaceRoot } from '@nx/devkit/internal';
import { runBenchmarks } from '@rasm/bench/runner';
import { NxError } from '@rasm/nx/errors';
import { Effect, Record } from 'effect';
import { suites } from '#/suites';

// --- [CONSTANTS] -----------------------------------------------------------------------

const modes = { default: 'gated', update: 'update', profile: 'diagnostic', smoke: 'diagnostic' } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(
        runBenchmarks({
            project: import.meta.dirname,
            ecosystem: 'nx',
            modes,
            suites: Record.map(
                suites,
                (measure) =>
                    ({ workspace, mode, paired, profiles }: { readonly workspace: string; readonly mode: keyof typeof modes; readonly paired: boolean; readonly profiles: string }) =>
                        measure({
                            workspace,
                            mode,
                            paired,
                            profiles,
                            nxJson: readNxJsonFromDisk(workspace),
                            loadGraph: Effect.tryPromise({
                                try: async () => {
                                    setWorkspaceRoot(workspace);
                                    resetWorkspaceContext();
                                    const graph = await createProjectGraphAsync({ exitOnError: false });
                                    return { graph, files: await createProjectFileMapUsingProjectGraph(graph) };
                                },
                                catch: NxError.from({ _tag: 'Refused', detail: 'could not construct the project graph' }, workspace),
                            }),
                        }),
            ),
        }).pipe(Effect.provide(layer)),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { modes };
