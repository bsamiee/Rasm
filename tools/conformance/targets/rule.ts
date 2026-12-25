import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { type ExecutorContext, readNxJson, readProjectsConfigurationFromProjectGraph, readTargetOptions } from '@nx/devkit';
import { createTaskId, expandDependencyConfigSyntaxSugar, normalizeDependencyConfigDefinition } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Formatter, Option, Predicate, Record, Result, Struct } from 'effect';
import projectSchema from 'nx/schemas/project-schema.json' with { type: 'json' };
import { findClosestMatches } from 'nx/src/utils/string-similarity';
import { refuseBySchema } from '#/refuse-by-schema';

// --- [VALUES] --------------------------------------------------------------------------

const RELEASE_PUBLISH_EXECUTORS = new Set([`${NxWorkspace.ownManifest.name}:release-publish`, '@nx/js:release-publish']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const refuseProject = refuseBySchema(projectSchema, 'project');
const suggest = (input: string, candidates: readonly string[]) =>
    findClosestMatches(input, candidates, 1)
        .map((name) => `, did you mean ${name}?`)
        .join('');

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'targets',
    category: 'consistency',
    description: 'Validates project schemas, executor options, explicit task dependencies, commands no executor runs, and caching of continuous tasks and release publishing.',
    implementation: ({ tree, projectGraph }) => {
        const executorContext: ExecutorContext = { root: tree.root, cwd: tree.root, isVerbose: false, projectGraph, projectsConfigurations: readProjectsConfigurationFromProjectGraph(projectGraph), nxJsonConfiguration: readNxJson(tree) ?? {} };
        const nodes = Record.values(projectGraph.nodes);
        const targets = nodes.flatMap(({ name, data }) => Record.collect(data.targets ?? {}, (target, configuration) => ({ name, target, configuration })));
        const targetNames = Array.dedupe(targets.map(Struct.get('target')));
        const violations: ConformanceViolation[] = [
            ...nodes.flatMap(({ name, data }) => Option.toArray(refuseProject(data)).map((message) => ({ sourceProject: name, message }))),
            ...targets
                .filter(({ configuration }) => configuration.executor !== undefined || configuration.command !== undefined)
                .flatMap(({ name, target, configuration }) =>
                    Array.filterMap([undefined, ...Record.keys(configuration.configurations ?? {})], (configurationName) =>
                        Result.try((): unknown => readTargetOptions({ project: name, target, configuration: configurationName ?? '' }, executorContext)).pipe(
                            Result.flip,
                            Result.map((cause) => ({ sourceProject: name, message: `${createTaskId(name, target, configurationName)} ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` })),
                        ),
                    ),
                ),
            ...targets.flatMap(({ name, target, configuration: { defaultConfiguration, configurations = {} } }) =>
                defaultConfiguration === undefined || Record.has(configurations, defaultConfiguration)
                    ? []
                    : [{ sourceProject: name, message: `${createTaskId(name, target, undefined)} defaultConfiguration ${Formatter.formatJson(defaultConfiguration)} is not defined in configurations${suggest(defaultConfiguration, Record.keys(configurations))}` }],
            ),
            ...targets.flatMap(({ name, target, configuration }) =>
                (configuration.dependsOn ?? [])
                    .map((entry) => ({ entry, dependency: expandDependencyConfigSyntaxSugar(entry, projectGraph, name) }))
                    .filter(({ dependency }) => dependency.projects !== undefined && !normalizeDependencyConfigDefinition(dependency, name, projectGraph, targetNames).some((selected) => selected.projects.some((project) => Record.has(projectGraph.nodes[project]?.data.targets ?? {}, selected.target))))
                    .map(({ entry, dependency }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} dependsOn ${Formatter.formatJson(entry)} names no target${suggest(dependency.target, targetNames) || ', name an existing one or drop it'}` })),
            ),
            ...targets
                .filter(({ configuration }) => configuration.executor === 'nx:noop' && [configuration, configuration.options, ...Record.values<string, unknown>(configuration.configurations ?? {})].some(Predicate.or(Predicate.hasProperty('command'), Predicate.hasProperty('commands'))))
                .map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} runs nx:noop and states commands it never runs, give them an executor or drop them` })),
            ...targets.filter(({ configuration }) => configuration.continuous === true && configuration.cache === true).map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} sets both continuous: true and cache: true, drop cache on a continuous target` })),
            ...targets
                .filter(({ target, configuration }) => configuration.cache === true && (target === 'nx-release-publish' || (configuration.executor !== undefined && RELEASE_PUBLISH_EXECUTORS.has(configuration.executor))))
                .map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} is cached, drop cache on a release publish target` })),
        ];
        return Promise.resolve({ severity: 'high', details: { violations } });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
