import { detectPackageManager, type ExecutorContext, getPackageManagerCommand } from '@nx/devkit';
import { createTaskId } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Order, Record, String, Struct } from 'effect';
import { Runtime } from '#/runtime';

// --- [OPERATIONS] ----------------------------------------------------------------------

const restore =
    ({ taskGraph, projectName = '', targetName = '', configurationName }: Pick<ExecutorContext, 'taskGraph' | 'projectName' | 'targetName' | 'configurationName'>) =>
    (tree: string, environment: Record.ReadonlyRecord<string, string>) => {
        const { exec, ciInstall } = getPackageManagerCommand(detectPackageManager(tree), tree);
        const env = { ...environment, NX_CACHE_DIRECTORY: undefined, NX_WORKSPACE_DATA_DIRECTORY: undefined, NX_PROJECT_GRAPH_CACHE_DIRECTORY: undefined };
        const prerequisites = (taskGraph?.dependencies[createTaskId(projectName, targetName, configurationName)] ?? []).flatMap(({ id }) => Array.fromNullishOr(taskGraph?.tasks[id]?.target));
        const selections = Record.values(Array.groupBy(prerequisites, ({ target, configuration = '' }) => `${target}:${configuration}`)).map((tasks) => ({ ...tasks[0], projects: tasks.map(Struct.get('project')).toSorted(Order.String) }));
        return Effect.andThen(
            run(String.split(ciInstall, ' '), { cwd: tree, env }),
            Effect.forEach(
                Record.values(Array.groupBy(selections, ({ configuration = '', projects }) => [configuration, ...projects].join())),
                (selected) => {
                    const [{ configuration, projects }] = selected;
                    return run([...String.split(exec, ' '), 'nx', 'run-many', `--targets=${selected.map(Struct.get('target')).join(',')}`, `--projects=${projects.join(',')}`, ...Array.fromNullishOr(configuration).map((name) => `--configuration=${name}`)], { cwd: tree, env, stdout: 'inherit', stderr: 'inherit' });
                },
                { discard: true },
            ),
        ).pipe(Runtime.provide);
    };

// --- [EXPORTS] -------------------------------------------------------------------------

export { restore };
