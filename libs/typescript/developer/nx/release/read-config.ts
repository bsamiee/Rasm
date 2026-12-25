import type { ExecutorContext } from '@nx/devkit';
import { Effect } from 'effect';
import { createNxReleaseConfig, handleNxReleaseConfigError } from 'nx/src/command-line/release/config/config';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readConfig = Effect.fnUntraced(function* ({ nxJsonConfiguration, projectGraph }: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph'>) {
    const { error, nxReleaseConfig } = yield* Effect.promise(() => createNxReleaseConfig(projectGraph, {}, nxJsonConfiguration.release));
    return error === null ? nxReleaseConfig : yield* Effect.promise(() => handleNxReleaseConfigError(error));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readConfig };
