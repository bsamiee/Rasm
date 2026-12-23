import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { createProjectFileMapUsingProjectGraph, createProjectGraphAsync } from '@nx/devkit';
import { readNxJsonFromDisk, resetWorkspaceContext, setWorkspaceRoot } from '@nx/devkit/internal';
import { runBenchmarks } from '@rasm/bench/runner';
import { NxError } from '@rasm/nx/errors';
import { Effect, Record, Schema } from 'effect';
import { suites } from '#/suites';

// --- [VALUES] --------------------------------------------------------------------------

const modes = ['profile'] as const;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

(import.meta.main ? runMain : undefined)?.(
    runBenchmarks({
        project: import.meta.dirname,
        ecosystem: 'nx',
        modes,
        suites: Record.map(
            suites,
            (measure, suite) =>
                ({ workspace, mode, profiles }: { readonly workspace: string; readonly mode: 'compare' | (typeof modes)[number]; readonly profiles: string }) =>
                    measure({
                        workspace,
                        mode,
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
                    }).pipe(Effect.mapError((error: Effect.Error<ReturnType<typeof measure>>) => (Schema.isSchemaError(error) ? NxError.of({ _tag: 'Undecodable' }, `${workspace} ${suite}`, error) : error))),
        ),
    }).pipe(Effect.provide(layer)),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { modes };
