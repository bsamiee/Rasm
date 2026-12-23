import { join } from 'node:path';
import { detectPackageManager, type ExecutorContext, getPackageManagerCommand } from '@nx/devkit';
import { createTaskId } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Effect, String } from 'effect';
import { sharedDataDirectory } from 'nx/src/utils/cache-directory';

// --- [OPERATIONS] ----------------------------------------------------------------------

const restore = ({ root, taskGraph, projectName = '', targetName = '', configurationName }: Pick<ExecutorContext, 'root' | 'taskGraph' | 'projectName' | 'targetName' | 'configurationName'>) =>
    Effect.fnUntraced(function* (tree: string) {
        const { exec, ciInstall } = getPackageManagerCommand(detectPackageManager(tree), tree);
        const env = { NX_CACHE_DIRECTORY: sharedDataDirectory(root, 'cache'), NX_WORKSPACE_DATA_DIRECTORY: sharedDataDirectory(root, 'workspace-data'), NX_PROJECT_GRAPH_CACHE_DIRECTORY: undefined, CACHE_DIR: join(tree, '.cache'), ARTIFACTS_DIR: join(tree, '.artifacts') };
        yield* run(String.split(ciInstall, ' '), { cwd: tree, env });
        yield* Effect.forEach(taskGraph?.dependencies[createTaskId(projectName, targetName, configurationName)] ?? [], ({ id }) => run([...String.split(exec, ' '), 'nx', 'run', id], { cwd: tree, env, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { restore };
