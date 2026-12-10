import { env } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BASE_ENV = { NX_TUI: 'false', NX_NO_CLOUD: 'true', NODE_DISABLE_COMPILE_CACHE: '1' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const WorkspaceEnv = {
    nx: fileURLToPath(import.meta.resolve('nx/bin/nx')),
    clean: (variables: Record.ReadonlyRecord<string, string> = {}): Record.ReadonlyRecord<string, string | undefined> => ({
        ...Record.filter(env, (value, key) => value !== undefined && !key.startsWith('NX_SELF_HOSTED_REMOTE_CACHE_') && key !== 'NX_PERF_LOGGING' && key !== 'NX_PROFILE' && key !== 'NODE_COMPILE_CACHE' && key !== 'NODE_DISABLE_COMPILE_CACHE'),
        ...BASE_ENV,
        ...variables,
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { WorkspaceEnv };
