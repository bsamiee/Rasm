import { isDeepStrictEqual } from 'node:util';
import { createConformanceRule } from '@nx/conformance';
import { type NxJsonConfiguration, type ProjectGraph, type ProjectGraphProjectNode, readNxJson, readProjectsConfigurationFromProjectGraph, type TargetDependencyConfig } from '@nx/devkit';
import { createTaskId, findMatchingTargetNames, getExecutorInformation, type NormalizedTargetDependencyConfig, normalizeDependencyConfigDefinition, parseExecutor } from '@nx/devkit/internal';
import { Ajv } from 'ajv';
import { Array, Formatter, Predicate, pipe, Record, Result, Struct, UndefinedOr } from 'effect';
import project from 'nx/schemas/project-schema.json' with { type: 'json' };
import { getInputs } from 'nx/src/hasher/task-hasher';
import { ProcessTasks } from 'nx/src/tasks-runner/create-task-graph';
import { isGlobPattern } from 'nx/src/utils/globs';
import { combineOptionsForExecutor } from 'nx/src/utils/params';

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolves = (graph: ProjectGraph, entry: string | TargetDependencyConfig, expanded: readonly NormalizedTargetDependencyConfig[]) =>
    isGlobPattern(Predicate.isString(entry) ? entry : entry.target) ? Array.isReadonlyArrayNonEmpty(expanded) : expanded.some(({ target, projects, dependencies = false }) => dependencies || projects.some((held) => target in (graph.nodes[held]?.data.targets ?? {})));

const same = <A extends object>(own: A, read: A) => isDeepStrictEqual(own, read) || (Predicate.hasProperty(read, 'dependentTasksOutputFiles') && isDeepStrictEqual(own, { ...read, transitive: true }));

const aggregated = (projectGraph: ProjectGraph, nxJson: NxJsonConfiguration) => {
    const tasks = new ProcessTasks({}, projectGraph);
    return (node: ProjectGraphProjectNode, { aggregate, pattern, tools }: { readonly aggregate: string; readonly pattern: string; readonly tools: ReadonlySet<string> }) => {
        const {
            name,
            data: { targets = {} },
        } = node;
        const hashed = (target: string) => Object.values(getInputs(tasks.createTask(createTaskId(name, target, undefined), node, target, undefined, {}), projectGraph, nxJson)).flat();
        const held = Record.keys(targets).filter((target) => tools.has(target));
        const forwarded = { target: pattern, params: 'forward' };
        return UndefinedOr.match(targets[aggregate], {
            onUndefined: () => (Array.isReadonlyArrayNonEmpty(held) ? [`holds ${held.join(', ')} and no ${aggregate} target, give it ${aggregate} over them`] : []),
            onDefined: ({ executor, dependsOn = [] }) => [
                ...(executor === 'nx:noop' && Array.containsWith(isDeepStrictEqual)([[forwarded], [{ ...forwarded, projects: [name] }]], dependsOn) ? [] : [`${aggregate} runs ${executor ?? 'a command'} after ${JSON.stringify(dependsOn)}, make it nx:noop depending on ${pattern} with its parameters forwarded`]),
                ...Array.match(held, {
                    onEmpty: () => [`${aggregate} runs no target matching ${pattern}, drop ${aggregate}`],
                    onNonEmpty: () => {
                        const own = hashed(aggregate);
                        const read = held.flatMap((tool) => hashed(tool).map((input) => [tool, input] as const));
                        return [
                            ...read.filter(([, input]) => !own.some((stated) => same(stated, input))).map(([tool, input]) => `${aggregate} lacks input ${JSON.stringify(input)} of ${tool}, add it`),
                            ...own.filter((stated) => !read.some(([, input]) => same(stated, input))).map((stated) => `${aggregate} reads input ${JSON.stringify(stated)} no target matching ${pattern} reads, drop it`),
                        ];
                    },
                }),
            ],
        }).map((fault) => ({ sourceProject: name, message: `${name} ${fault}` }));
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

export default createConformanceRule({
    name: 'targets',
    category: 'consistency',
    description:
        "Holds every project under Nx's project schema and the options of every target and configuration under its executor's schema, resolves every dependsOn entry to a target, as an entry reaching none plans nothing, an exact ^ entry excepted, which Nx plans over the graph edges of each platform without a warning, and, for each target name forwarding the parameters of the run to a glob of targets and matching no such glob itself, gives a project an nx:noop target of that name exactly where it holds targets the glob matches, depending on them alone with its parameters forwarded and hashing exactly the inputs Nx hashes for them, with no other target depending on it, as Nx forwards the parameters of the run to its tool targets",
    implementation: ({ tree, projectGraph }) => {
        const faulted = aggregated(projectGraph, readNxJson(tree) ?? {});
        const validator = new Ajv({ strict: false, allErrors: true });
        const configured = validator.compile(project);
        const { projects } = readProjectsConfigurationFromProjectGraph(projectGraph);
        const nodes = Object.values(projectGraph.nodes);
        const declared = nodes.flatMap(({ name, data }) => Record.collect(data.targets ?? {}, (target, configuration) => ({ name, target, configuration })));
        const names = Array.dedupe(declared.map(Struct.get('target')));
        const entries = declared.flatMap(({ name, target, configuration }) => (configuration.dependsOn ?? []).map((entry) => ({ name, target, entry, expanded: normalizeDependencyConfigDefinition(Predicate.isString(entry) ? entry : { ...entry }, name, projectGraph, [...names]) })));
        const forwarding = pipe(
            entries,
            Array.filterMap(({ target, entry }) => (!Predicate.isString(entry) && entry.params === 'forward' && isGlobPattern(entry.target) ? Result.succeed({ aggregate: target, pattern: entry.target }) : Result.failVoid)),
            Array.groupBy(Struct.get('aggregate')),
            Record.collect((aggregate, rows) => Array.dedupe(rows.map(Struct.get('pattern'))).map((pattern) => ({ aggregate, pattern, tools: new Set(findMatchingTargetNames(pattern, names)) }))),
            Array.flatten,
        );
        const aggregates = forwarding.filter(({ aggregate }) => !forwarding.some(({ tools }) => tools.has(aggregate)));
        const patterns = Array.groupBy(aggregates, Struct.get('aggregate'));
        const violations = [
            ...Array.filterMap(nodes, ({ name, data }) => (configured(data) ? Result.failVoid : Result.succeed({ sourceProject: name, message: `${name} ${validator.errorsText(configured.errors)}` }))),
            ...pipe(
                declared,
                Array.flatMap(({ name, target, configuration }) => ['', ...Record.keys(configuration.configurations ?? {})].map((named) => ({ name, label: createTaskId(name, target, named), configuration, named }))),
                Array.map(({ name, label, configuration, named }) => ({ name, label, checked: Result.try((): unknown => combineOptionsForExecutor({}, named, configuration, getExecutorInformation(...parseExecutor(configuration.executor ?? 'nx:run-commands'), tree.root, projects).schema, null, null)) })),
                Array.filterMap(({ name, label, checked }) => Result.map(Result.flip(checked), (cause) => ({ sourceProject: name, message: `${label} ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` }))),
            ),
            ...entries.filter(({ entry, expanded }) => !resolves(projectGraph, entry, expanded)).map(({ name, target, entry }) => ({ sourceProject: name, message: `${name}:${target} dependsOn ${JSON.stringify(entry)} names no target, name an existing target or drop the entry` })),
            ...entries.flatMap(({ name, target, expanded }) =>
                expanded.flatMap(({ target: depended }) => (patterns[depended] ?? []).map(({ pattern }) => ({ sourceProject: name, message: `${name} ${target} depends on ${depended}, which forwards the parameters of the run to its tool targets, depend on ${pattern} in its place` }))),
            ),
            ...Array.cartesian(nodes, aggregates).flatMap(([node, aggregate]) => faulted(node, aggregate)),
        ];
        return Promise.resolve({ severity: 'high' as const, details: { violations } });
    },
});
