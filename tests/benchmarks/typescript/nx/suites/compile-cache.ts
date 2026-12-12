import { join } from 'node:path';
import { execPath } from 'node:process';
import { NxError } from '@rasm/nx/errors';
import { run } from '@rasm/process/child/run';
import { WorkspaceEnv } from '@rasm/testing/nx/workspace-env';
import { Effect, FileSystem } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHOW_PROJECTS = ['show', 'projects', '--json'];
const MAX_COMPILE_CACHE_FILES = 5000;

// --- [OPERATIONS] ----------------------------------------------------------------------

const compileCache = Effect.fnUntraced(function* () {
    const fs = yield* FileSystem.FileSystem;
    const compileDir = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-compile-cache-' });
    const workspaceDir = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-cache-graph-' });
    const variables = { NX_DAEMON: 'false', NX_WORKSPACE_DATA_DIRECTORY: workspaceDir, NODE_COMPILE_CACHE: compileDir, NODE_DISABLE_COMPILE_CACHE: '0' };
    yield* Effect.forEach([1, 2], () => run([execPath, WorkspaceEnv.nx, ...SHOW_PROJECTS], { env: WorkspaceEnv.clean(variables), extendEnv: false }), { discard: true });
    const entries = yield* fs.readDirectory(compileDir, { recursive: true });
    const files = yield* Effect.filter(entries, (entry) => fs.stat(join(compileDir, entry)).pipe(Effect.map(({ type }) => type === 'File')), { concurrency: 'unbounded' });
    if (files.length === 0 || files.length > MAX_COMPILE_CACHE_FILES) {
        return yield* NxError.of({ _tag: 'Mismatch', field: 'compile cache files', expected: `1..${MAX_COMPILE_CACHE_FILES}`, actual: String(files.length) }, 'cache:node-compile-cache');
    }
    return files.length;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { compileCache };
