import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { type ExecutorContext, readNxJson, readProjectsConfigurationFromProjectGraph, readTargetOptions } from '@nx/devkit';
import { createTaskId, expandDependencyConfigSyntaxSugar, normalizeDependencyConfigDefinition } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Formatter, Predicate, Record, Result, Struct } from 'effect';
import { findClosestMatches } from 'nx/src/utils/string-similarity';

// --- [VALUES] --------------------------------------------------------------------------

const RELEASE_PUBLISH_EXECUTORS = new Set([`${NxWorkspace.ownManifest.name}:release-publish`, '@nx/js:release-publish']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const suggest = (input: string, candidates: readonly string[]) =>
    findClosestMatches(input, candidates, 1)
        .map((name) => `, did you mean ${name}?`)
        .join('');

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'targets',
    category: 'consistency',
    description: 'Validates executor options, explicit task dependencies, commands no executor runs, and caching of continuous tasks and release publishing.',
    implementation: ({ tree, projectGraph }) => {
        const executorContext: ExecutorContext = { root: tree.root, cwd: tree.root, isVerbose: false, projectGraph, projectsConfigurations: readProjectsConfigurationFromProjectGraph(projectGraph), nxJsonConfiguration: readNxJson(tree) ?? {} };
        const targets = Record.values(projectGraph.nodes).flatMap(NxWorkspace.targets);
        const targetNames = Array.dedupe(targets.map(Struct.get('target')));
        const violations: ConformanceViolation[] = [
            ...targets
                .filter(({ configuration }) => configuration.executor !== undefined || configuration.command !== undefined)
                .flatMap(({ variants }) =>
                    Array.filterMap(variants, ({ project, target, configuration }) =>
                        Result.try((): unknown => readTargetOptions({ project, target, configuration: configuration ?? '' }, executorContext)).pipe(
                            Result.flip,
                            Result.map((cause) => ({ sourceProject: project, message: `${createTaskId(project, target, configuration)} ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` })),
                        ),
                    ),
                ),
            ...targets.flatMap(({ node: { name }, id, configuration: { defaultConfiguration, configurations = {} } }) =>
                defaultConfiguration === undefined || Record.has(configurations, defaultConfiguration) ? [] : [{ sourceProject: name, message: `${id} defaultConfiguration ${Formatter.formatJson(defaultConfiguration)} is not defined in configurations${suggest(defaultConfiguration, Record.keys(configurations))}` }],
            ),
            ...targets.flatMap(({ node: { name }, id, configuration }) =>
                (configuration.dependsOn ?? []).flatMap((entry) => {
                    const dependency = expandDependencyConfigSyntaxSugar(entry, projectGraph, name);
                    const isResolved = dependency.projects === undefined || normalizeDependencyConfigDefinition(dependency, name, projectGraph, targetNames).some((selected) => selected.projects.some((project) => Record.has(projectGraph.nodes[project]?.data.targets ?? {}, selected.target)));
                    return isResolved ? [] : [{ sourceProject: name, message: `${id} dependsOn ${Formatter.formatJson(entry)} names no target${suggest(dependency.target, targetNames) || ', name an existing one or drop it'}` }];
                }),
            ),
            ...targets
                .filter(({ configuration }) => configuration.executor === 'nx:noop' && [configuration, configuration.options, ...Record.values<string, unknown>(configuration.configurations ?? {})].some(Predicate.or(Predicate.hasProperty('command'), Predicate.hasProperty('commands'))))
                .map(({ node: { name }, id }) => ({ sourceProject: name, message: `${id} runs nx:noop and states commands it never runs, give them an executor or drop them` })),
            ...targets.filter(({ configuration }) => configuration.continuous === true && configuration.cache === true).map(({ node: { name }, id }) => ({ sourceProject: name, message: `${id} sets both continuous: true and cache: true, drop cache on a continuous target` })),
            ...targets
                .filter(({ target, configuration }) => configuration.cache === true && (target === 'nx-release-publish' || (configuration.executor !== undefined && RELEASE_PUBLISH_EXECUTORS.has(configuration.executor))))
                .map(({ node: { name }, id }) => ({ sourceProject: name, message: `${id} is cached, drop cache on a release publish target` })),
        ];
        return Promise.resolve({ severity: 'high', details: { violations } });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
