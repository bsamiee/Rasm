import { createConformanceRule } from '@nx/conformance';
import { readProjectsConfigurationFromProjectGraph } from '@nx/devkit';
import { createTaskId, expandDependencyConfigSyntaxSugar, findMatchingTargetNames, getExecutorInformation, normalizeDependencyConfigDefinition, parseExecutor } from '@nx/devkit/internal';
import { Ajv } from 'ajv';
import { Array, Formatter, pipe, Record, Result, Struct } from 'effect';
import project from 'nx/schemas/project-schema.json' with { type: 'json' };
import { isGlobPattern } from 'nx/src/utils/globs';
import { combineOptionsForExecutor } from 'nx/src/utils/params';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default createConformanceRule({
    name: 'targets',
    category: 'consistency',
    description: '',
    implementation: ({ tree, projectGraph }) => {
        const validator = new Ajv({ strict: false, allErrors: true });
        const configured = validator.compile(project);
        const { projects } = readProjectsConfigurationFromProjectGraph(projectGraph);
        const nodes = Record.values(projectGraph.nodes);
        const declared = nodes.flatMap(({ name, data }) => Record.collect(data.targets ?? {}, (target, configuration) => ({ name, target, configuration })));
        const names = Array.dedupe(declared.map(Struct.get('target')));
        const entries = declared.flatMap(({ name, target, configuration }) =>
            (configuration.dependsOn ?? []).map((entry) => {
                const stated = expandDependencyConfigSyntaxSugar(entry, projectGraph, name);
                return { name, target, entry, stated, expanded: normalizeDependencyConfigDefinition(stated, name, projectGraph, names) };
            }),
        );
        const forwarding = pipe(
            entries,
            Array.filterMap(({ target, stated }) => (stated.params === 'forward' && isGlobPattern(stated.target) ? Result.succeed({ aggregate: target, pattern: stated.target }) : Result.failVoid)),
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
                Array.filterMap(({ name, label, checked }) => Result.flip(checked).pipe(Result.map((cause) => ({ sourceProject: name, message: `${label} ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` })))),
            ),
            ...entries
                .filter(({ stated, expanded }) => !expanded.some((selected) => selected.dependencies === true || (stated.projects === undefined && isGlobPattern(stated.target)) || selected.projects.some((held) => selected.target in (projectGraph.nodes[held]?.data.targets ?? {}))))
                .map(({ name, target, entry }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} dependsOn ${JSON.stringify(entry)} names no target, name an existing one or drop it` })),
            ...entries.flatMap(({ name, target, expanded }) =>
                expanded.flatMap(({ target: depended }) => (patterns[depended] ?? []).map(({ pattern }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} depends on ${depended}, which forwards run parameters to its tool targets, depend on ${pattern}` }))),
            ),
        ];
        return Promise.resolve({ severity: 'high' as const, details: { violations } });
    },
});
