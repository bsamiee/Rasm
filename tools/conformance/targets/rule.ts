import { platform } from 'node:process';
import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { type ExecutorContext, readNxJson, readProjectsConfigurationFromProjectGraph, readTargetOptions } from '@nx/devkit';
import { createTaskId, expandDependencyConfigSyntaxSugar, normalizeDependencyConfigDefinition } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Ajv } from 'ajv';
import { Array, Formatter, Option, Predicate, Record, Result, Struct } from 'effect';
import projectSchema from 'nx/schemas/project-schema.json' with { type: 'json' };

// --- [VALUES] --------------------------------------------------------------------------

const RELEASE_PUBLISH_EXECUTORS = new Set([`${NxWorkspace.library.name}:release-publish`, '@nx/js:release-publish']);

const PROJECT_VALIDATOR = new Ajv({ strict: false, allErrors: true });
const VALIDATE_PROJECT = PROJECT_VALIDATOR.compile(projectSchema);

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'targets',
    category: 'consistency',
    description: 'Validates project schemas, executor options, explicit task dependencies, commands no executor runs, and scheduling or caching of continuous tasks and release publishing.',
    implementation: ({ tree, projectGraph }) => {
        const executorContext: ExecutorContext = { root: tree.root, cwd: tree.root, isVerbose: false, projectGraph, projectsConfigurations: readProjectsConfigurationFromProjectGraph(projectGraph), nxJsonConfiguration: readNxJson(tree) ?? {} };
        const nodes = Record.values(projectGraph.nodes);
        const targets = nodes.flatMap(({ name, data }) => Record.collect(data.targets ?? {}, (target, configuration) => ({ name, target, configuration })));
        const targetNames = Array.dedupe(targets.map(Struct.get('target')));
        const dependsOnEntries = targets.flatMap(({ name, target, configuration }) =>
            (configuration.dependsOn ?? []).map((entry) => {
                const stated = expandDependencyConfigSyntaxSugar(entry, projectGraph, name);
                const resolved = normalizeDependencyConfigDefinition(stated, name, projectGraph, targetNames).flatMap((selected) =>
                    (stated.projects === undefined && selected.dependencies === true ? (projectGraph.dependencies[name] ?? []).map(Struct.get('target')) : selected.projects).flatMap((project) =>
                        Record.get(projectGraph.nodes[project]?.data.targets ?? {}, selected.target).pipe(
                            Option.map((depConfig) => ({ project, target: selected.target, configuration: depConfig })),
                            Option.toArray,
                        ),
                    ),
                );
                return { name, target, configuration, entry, stated, resolved };
            }),
        );
        const continuousViolations = Array.dedupeWith(
            dependsOnEntries.flatMap(({ name, target, configuration, resolved }) =>
                resolved.flatMap((dep) =>
                    dep.configuration.continuous === true
                        ? [
                              ...(configuration.parallelism === false ? [{ sourceProject: name, message: `${createTaskId(name, target, undefined)} sets parallelism: false while depending on continuous target ${createTaskId(dep.project, dep.target, undefined)}, enable parallelism or drop that dependency` }] : []),
                              ...(dep.configuration.parallelism === false
                                  ? [{ sourceProject: dep.project, message: `${createTaskId(dep.project, dep.target, undefined)} is continuous with parallelism: false while depended on by ${createTaskId(name, target, undefined)}, enable parallelism on the continuous target` }]
                                  : []),
                          ]
                        : [],
                ),
            ),
            (first, next) => first.sourceProject === next.sourceProject && first.message === next.message,
        );
        const violations: ConformanceViolation[] = [
            ...Array.filterMap(nodes, ({ name, data }) => (VALIDATE_PROJECT(data) ? Result.failVoid : Result.succeed({ sourceProject: name, message: PROJECT_VALIDATOR.errorsText(VALIDATE_PROJECT.errors, { dataVar: 'project' }) }))),
            ...targets
                .filter(({ configuration }) => configuration.executor !== undefined || configuration.command !== undefined)
                .flatMap(({ name, target, configuration }) =>
                    Array.filterMap([undefined, ...Record.keys(configuration.configurations ?? {})], (named) =>
                        Result.try((): unknown => readTargetOptions({ project: name, target, configuration: named ?? '' }, executorContext)).pipe(
                            Result.flip,
                            Result.map((cause) => ({ sourceProject: name, message: `${createTaskId(name, target, named)} ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` })),
                        ),
                    ),
                ),
            ...targets
                .filter(({ configuration }) => configuration.defaultConfiguration !== undefined && !Record.has(configuration.configurations ?? {}, configuration.defaultConfiguration))
                .map(({ name, target, configuration }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} defaultConfiguration ${Formatter.formatJson(configuration.defaultConfiguration)} is not defined in configurations` })),
            ...dependsOnEntries
                .filter(({ name, stated, resolved }) => {
                    const platforms: unknown = projectGraph.nodes[name]?.data.metadata?.['platforms'];
                    return stated.projects !== undefined && resolved.length === 0 && (!Array.isArray(platforms) || platforms.includes(platform));
                })
                .map(({ name, target, entry }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} dependsOn ${Formatter.formatJson(entry)} names no target, name an existing one or drop it` })),
            ...targets
                .filter(({ configuration }) => configuration.executor === 'nx:noop' && [configuration, configuration.options, ...Record.values<string, unknown>(configuration.configurations ?? {})].some(Predicate.or(Predicate.hasProperty('command'), Predicate.hasProperty('commands'))))
                .map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} runs nx:noop and states commands it never runs, give them an executor or drop them` })),
            ...targets.filter(({ configuration }) => configuration.continuous === true && configuration.cache === true).map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} sets both continuous: true and cache: true, drop cache on a continuous target` })),
            ...continuousViolations,
            ...targets
                .filter(({ target, configuration }) => configuration.cache === true && (target === 'nx-release-publish' || (configuration.executor !== undefined && RELEASE_PUBLISH_EXECUTORS.has(configuration.executor))))
                .map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} is cached, drop cache on a release publish target` })),
        ];
        return Promise.resolve({ severity: 'high', details: { violations } });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
