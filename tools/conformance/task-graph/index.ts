import { createConformanceRule, type ConformanceViolation } from '@nx/conformance';
import { type ProjectGraph, readNxJson, type TaskGraph } from '@nx/devkit';
import { createTaskId, getExecutorNameForTask, getTargetConfigurationForTask, isCacheableTask, normalizeDependencyConfigDefinition } from '@nx/devkit/internal';
import { Clean } from '@rasm/nx/executors/clean';
import { EXECUTORS } from '@rasm/nx/inference';
import { Array, Effect, Formatter, Graph, Option, Record, Result, Schema, Struct } from 'effect';
import { createTaskGraph, createTaskGraphWithDependencyOverrides } from 'nx/src/tasks-runner/create-task-graph';
import { validateOutputs } from 'nx/src/tasks-runner/utils';
import { isGlobPattern } from 'nx/src/utils/globs';
import { cacheInputs } from '#/task-graph/cache-inputs';
import { outputOwnership } from '#/task-graph/cache-outputs';

// --- [TYPES] ---------------------------------------------------------------------------

interface Options {
    readonly requireCleanCoverage?: boolean;
}

// --- [MODELS] --------------------------------------------------------------------------

const CleanTargets = Clean.mapFields(Struct.pick(['targets']));

// --- [OPERATIONS] ----------------------------------------------------------------------

const dependenciesOf = (graph: TaskGraph, id: string) => [...(graph.dependencies[id] ?? []), ...(graph.continuousDependencies[id] ?? [])].map(({ id: dependency }) => dependency);

const matchingDependencies = (graph: TaskGraph, edges: readonly string[], selectors: ReturnType<typeof normalizeDependencyConfigDefinition>) =>
    edges.filter((edge) => {
        const selected = graph.tasks[edge]?.target;
        return selected !== undefined && selectors.some((selector) => selected.target === selector.target && (!Object.hasOwn(selector, 'projects') || selector.projects.includes(selected.project)));
    });

const forwardedOverrides = (projectGraph: ProjectGraph, graph: TaskGraph, targetNames: string[]): ConformanceViolation[] => {
    const forwarded = Record.map(graph.tasks, ({ id, target: { project, target } }) => {
        const dependsOn = projectGraph.nodes[project]?.data.targets?.[target]?.dependsOn ?? [];
        const edges = dependenciesOf(graph, id);
        return dependsOn.flatMap((entry) => {
            if (typeof entry === 'string' || entry.params !== 'forward' || !isGlobPattern(entry.target)) {
                return [];
            }
            const selectors = normalizeDependencyConfigDefinition(entry, project, projectGraph, targetNames);
            const tools = matchingDependencies(graph, edges, selectors);
            return tools.length === 0 ? [] : [{ pattern: entry.target, tools }];
        });
    });

    return Object.values(graph.tasks).flatMap(({ id, target: { project, target } }) =>
        dependenciesOf(graph, id)
            .filter((dependency) => !(forwarded[id] ?? []).some(({ tools }) => tools.includes(dependency)))
            .flatMap((dependency) =>
                (forwarded[dependency] ?? []).map(({ pattern }) => ({
                    sourceProject: project,
                    message: `${project} ${target} depends on ${graph.tasks[dependency]?.target.target}, which forwards the parameters of the run to its tool targets, depend on ${pattern} in its place (${dependency})`,
                })),
            ),
    );
};

const cleanedTargets = (project: string, projectGraph: ProjectGraph, { tasks }: TaskGraph) =>
    new Set(
        Object.values(tasks).flatMap((task) => {
            const clean = getTargetConfigurationForTask(task, projectGraph);
            if (task.target.project !== project || clean?.executor !== EXECUTORS.clean) {
                return [];
            }
            const { configuration } = task.target;
            const options: unknown = { ...clean.options, ...(configuration === undefined ? {} : clean.configurations?.[configuration]), ...task.overrides };
            return Option.toArray(Schema.decodeUnknownOption(CleanTargets)(options)).flatMap(Struct.get('targets'));
        }),
    );

const cleanReachability = (projectGraph: ProjectGraph, graph: TaskGraph, requireCoverage: boolean): ConformanceViolation[] => {
    const tasks = Object.values(graph.tasks);
    const indexes = new Map(tasks.map(({ id }, index) => [id, index]));
    const cleaning = tasks.filter((task) => getExecutorNameForTask(task, projectGraph) === EXECUTORS.clean);
    const cleaningIds = new Set(cleaning.map(({ id }) => id));
    const dependencies = Graph.fromSnapshot({
        type: 'directed',
        nodes: tasks.map((data, index) => ({ index, data })),
        edges: tasks.flatMap(({ id }, source) => dependenciesOf(graph, id).flatMap((edge) => Array.fromNullishOr(indexes.get(edge)).map((target) => ({ source, target, data: undefined })))).map((edge, index) => ({ ...edge, index })),
    });
    const fromClean = requireCoverage ? tasks.filter(({ target }) => target.target === 'clean') : [];
    const fromExecutors = cleaning.flatMap(({ id }) => Array.fromNullishOr(indexes.get(id)));
    const removed = new Map(
        fromClean.map(({ target: { project, target } }) => [
            project,
            Result.map(
                Result.try(() => createTaskGraph(projectGraph, {}, [project], [target], undefined, {})),
                (plan) => cleanedTargets(project, projectGraph, plan),
            ),
        ]),
    );

    return [
        ...cleaning.filter(isCacheableTask).map(({ id, target }) => ({ sourceProject: target.project, message: `${id} caches a destructive clean task, disable caching so every invocation removes the outputs` })),
        ...dependencies
            .pipe(Graph.dfs({ start: fromExecutors, direction: 'incoming' }), Graph.values, Array.fromIterable)
            .filter((task) => isCacheableTask(task) && !cleaningIds.has(task.id))
            .map(({ id, target }) => ({ sourceProject: target.project, message: `${id} is cached and depends on a ${EXECUTORS.clean} task, which deletes outputs before every replay, drop that dependsOn entry` })),
        ...Array.filterMap([...removed], ([project, plan]) => Result.map(Result.flip(plan), (cause) => ({ sourceProject: project, message: `${project}:clean could not be planned. ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` }))),
        ...tasks
            .filter(({ target: { project, target }, cache }) => {
                const clean = removed.get(project);
                return requireCoverage && cache && (projectGraph.nodes[project]?.data.targets?.[target]?.outputs?.length ?? 0) > 0 && (clean === undefined || (Result.isSuccess(clean) && !clean.success.has(target)));
            })
            .map(({ target: { project, target } }) => ({ sourceProject: project, message: `${project}:${target} is cached and declares outputs no ${EXECUTORS.clean} target of ${project} names on its clean path, make the executor reachable from clean and name the cached target` })),
    ];
};

const invalidOutputs = (projectGraph: ProjectGraph) =>
    Object.values(projectGraph.nodes).flatMap(({ name, data }) =>
        Array.filterMap(Record.toEntries(data.targets ?? {}), ([target, { outputs }]) => {
            const checked = Result.try(() => {
                if (outputs !== undefined) {
                    validateOutputs(outputs);
                }
            });
            return Result.map(Result.flip(checked), (cause) => ({ project: name, target, message: `${name}:${target} has invalid outputs. ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` }));
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

export default createConformanceRule<Options | undefined>({
    name: 'task-graph',
    category: 'reliability',
    description: 'Checks aggregate argument forwarding, reachable clean tasks, cache output ownership, and portable cache inputs on the resolved Nx graph.',
    implementation: ({ tree, projectGraph, ruleOptions }) =>
        Effect.gen(function* () {
            const invalid = invalidOutputs(projectGraph);
            const invalidIds = new Set(invalid.map(({ project, target }) => createTaskId(project, target, undefined)));
            const planningGraph =
                invalidIds.size === 0
                    ? projectGraph
                    : {
                          ...projectGraph,
                          nodes: Record.map(projectGraph.nodes, (node) => ({ ...node, data: { ...node.data, targets: Record.map(node.data.targets ?? {}, (configuration, target) => (invalidIds.has(createTaskId(node.name, target, undefined)) ? { ...configuration, outputs: [] } : configuration)) } })),
                      };
            const projects = Object.values(planningGraph.nodes).filter(({ data }) => Object.keys(data.targets ?? {}).length > 0);
            const targetNames = Array.dedupe(projects.flatMap(({ data }) => Record.keys(data.targets ?? {})));
            const planned = Result.try(() => createTaskGraphWithDependencyOverrides(planningGraph, {}, projects.map(Struct.get('name')), targetNames, undefined, {}));
            const violations = yield* Result.match(planned, {
                onFailure: (cause) => {
                    const cached = projects.flatMap(({ name, data }) =>
                        Record.collect(
                            Record.filter(data.targets ?? {}, ({ cache }) => cache === true),
                            (target) => ({ id: createTaskId(name, target, undefined), target: { project: name, target } }),
                        ),
                    );
                    return Effect.succeed<ConformanceViolation[]>([{ workspaceViolation: true, message: `Nx could not plan the task graph. ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` }, ...outputOwnership(tree, planningGraph, cached, {})]);
                },
                onSuccess: ({ taskGraph, dependencyOverrides }) => {
                    const cached = Object.values(taskGraph.tasks).filter(isCacheableTask);
                    const independent = [...forwardedOverrides(planningGraph, taskGraph, targetNames), ...cleanReachability(planningGraph, taskGraph, ruleOptions?.requireCleanCoverage === true), ...outputOwnership(tree, planningGraph, cached, dependencyOverrides)];
                    return cacheInputs(tree.root, planningGraph, readNxJson(tree) ?? {}, taskGraph, cached, dependencyOverrides).pipe(
                        Effect.catch((error) => Effect.succeed([{ workspaceViolation: true, message: `Nx could not inspect cache inputs. ${error.message}` }])),
                        Effect.map((inputs) => [...independent, ...inputs]),
                    );
                },
            });
            return { severity: 'high' as const, details: { violations: [...invalid.map(({ project, message }) => ({ sourceProject: project, message })), ...violations] } };
        }).pipe(Effect.runPromise),
});
