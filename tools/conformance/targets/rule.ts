import { createConformanceRule } from '@nx/conformance';
import { type ProjectGraph, readProjectsConfigurationFromProjectGraph, type TargetDependencyConfig } from '@nx/devkit';
import { createTaskId, expandDependencyConfigSyntaxSugar, findMatchingTargetNames, getExecutorInformation, type NormalizedTargetDependencyConfig, normalizeDependencyConfigDefinition, parseExecutor } from '@nx/devkit/internal';
import { Ajv } from 'ajv';
import { Array, Formatter, Predicate, pipe, Record, Result, Struct } from 'effect';
import project from 'nx/schemas/project-schema.json' with { type: 'json' };
import { isGlobPattern } from 'nx/src/utils/globs';
import { combineOptionsForExecutor } from 'nx/src/utils/params';

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolves = (graph: ProjectGraph, name: string, entry: string | TargetDependencyConfig, expanded: readonly NormalizedTargetDependencyConfig[]) => {
    const { projects, target } = expandDependencyConfigSyntaxSugar(entry, graph, name);
    return expanded.some((selected) => selected.dependencies === true || (projects === undefined && isGlobPattern(target)) || selected.projects.some((held) => selected.target in (graph.nodes[held]?.data.targets ?? {})));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

export default createConformanceRule({
    name: 'targets',
    category: 'consistency',
    description:
        "Holds every project under Nx's project schema and the options of every target and configuration under its executor's schema, resolves every dependsOn entry to a target, and a glob naming projects to a target of those projects, as an entry reaching none plans nothing, an exact ^ entry excepted, which Nx plans over the graph edges of each platform without a warning, and keeps every target from depending on a target that forwards the parameters of the run to a glob of tool targets matching no such glob itself, as Nx passes the parameters of the run through that target to its tool targets",
    implementation: ({ tree, projectGraph }) => {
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
            Array.dedupeWith((left, right) => left.aggregate === right.aggregate && left.pattern === right.pattern),
            Array.map(({ aggregate, pattern }) => ({ aggregate, pattern, tools: new Set(findMatchingTargetNames(pattern, names)) })),
        );
        const patterns = Array.groupBy(
            forwarding.filter(({ aggregate }) => !forwarding.some(({ tools }) => tools.has(aggregate))),
            Struct.get('aggregate'),
        );
        const violations = [
            ...Array.filterMap(nodes, ({ name, data }) => (configured(data) ? Result.failVoid : Result.succeed({ sourceProject: name, message: `${name} ${validator.errorsText(configured.errors)}` }))),
            ...pipe(
                declared,
                Array.flatMap(({ name, target, configuration }) => ['', ...Record.keys(configuration.configurations ?? {})].map((named) => ({ name, label: createTaskId(name, target, named), configuration, named }))),
                Array.map(({ name, label, configuration, named }) => ({ name, label, checked: Result.try((): unknown => combineOptionsForExecutor({}, named, configuration, getExecutorInformation(...parseExecutor(configuration.executor ?? 'nx:run-commands'), tree.root, projects).schema, null, null)) })),
                Array.filterMap(({ name, label, checked }) => Result.map(Result.flip(checked), (cause) => ({ sourceProject: name, message: `${label} ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` }))),
            ),
            ...entries.filter(({ name, entry, expanded }) => !resolves(projectGraph, name, entry, expanded)).map(({ name, target, entry }) => ({ sourceProject: name, message: `${name}:${target} dependsOn ${JSON.stringify(entry)} names no target, name an existing target or drop the entry` })),
            ...entries.flatMap(({ name, target, expanded }) =>
                expanded.flatMap(({ target: depended }) => (patterns[depended] ?? []).map(({ pattern }) => ({ sourceProject: name, message: `${name} ${target} depends on ${depended}, which forwards the parameters of the run to its tool targets, depend on ${pattern} in its place` }))),
            ),
        ];
        return Promise.resolve({ severity: 'high' as const, details: { violations } });
    },
});
