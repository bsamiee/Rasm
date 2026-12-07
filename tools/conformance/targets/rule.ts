import { createRequire } from 'node:module';
import { posix } from 'node:path';
import { createConformanceRule } from '@nx/conformance';
import { escapeGlob, type ExecutorContext, type ProjectGraph, type ProjectGraphProjectNode, readNxJson, readProjectsConfigurationFromProjectGraph, readTargetOptions, type TargetConfiguration } from '@nx/devkit';
import { createTaskId, expandDependencyConfigSyntaxSugar, findMatchingTargetNames, normalizeDependencyConfigDefinition, resolveCommandSyntacticSugar } from '@nx/devkit/internal';
import { Ajv } from 'ajv';
import { Array, Formatter, Option, pipe, Record, Result, Schema, Struct } from 'effect';

// --- [SERVICES] ------------------------------------------------------------------------

const PROJECT_VALIDATOR = new Ajv({ strict: false, allErrors: true });
const VALIDATE_PROJECT = PROJECT_VALIDATOR.compile(Result.getOrThrow(Schema.decodeUnknownResult(Schema.Record(Schema.String, Schema.Unknown))(createRequire(import.meta.url)('nx/schemas/project-schema.json'))));
const ENCODE_JSON = Schema.encodeUnknownResult(Schema.fromJsonString(Schema.Unknown));
const formatJson = (value: unknown): string => Result.getOrElse(ENCODE_JSON(value), () => Formatter.format(value));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isGlob = (pattern: string) => escapeGlob(pattern) !== pattern;

const formatCause = (cause: unknown) => (Error.isError(cause) ? cause.message : Formatter.format(cause));

const normalizeTarget = (target: TargetConfiguration, id: string): Result.Result<TargetConfiguration, unknown> =>
    Result.try(() => {
        const resolved = resolveCommandSyntacticSugar(target, id);
        return resolved.executor === undefined ? { ...resolved, executor: 'nx:noop' } : resolved;
    });

const resolveTransitiveOwners = (start: string, depended: string, projectGraph: ProjectGraph): readonly string[] => {
    const visited = new Set([start]);
    const walk = (project: string): readonly string[] =>
        (projectGraph.dependencies[project] ?? []).flatMap(({ target: neighbor }) =>
            visited.has(neighbor)
                ? []
                : (() => {
                      visited.add(neighbor);
                      return Option.match(Option.fromUndefinedOr(projectGraph.nodes[neighbor]), {
                          onNone: Array.empty<string>,
                          onSome: (node) => (depended in (node.data.targets ?? {}) ? [neighbor] : walk(neighbor)),
                      });
                  })(),
        );
    return walk(start);
};

const brokenGraphEdges = ({ nodes, dependencies, externalNodes = {} }: ProjectGraph) =>
    Record.toEntries(dependencies).flatMap(([source, edges]) =>
        edges
            .filter(({ target }) => !(target in nodes) && !(target in externalNodes))
            .map(({ target }) => ({
                sourceProject: source,
                message: `${source} depends on ${target}, which no project or external node in the workspace graph provides`,
            })),
    );

const danglingImplicitDependencies = (nodes: readonly ProjectGraphProjectNode[], graphNodes: ProjectGraph['nodes']) => {
    const projectNames = Record.keys(graphNodes);
    return nodes.flatMap(({ name, data }) =>
        (data.implicitDependencies ?? [])
            .filter((entry) => {
                const ref = entry.startsWith('!') ? entry.slice(1) : entry;
                return ref === '' || (!ref.startsWith('tag:') && !(isGlob(ref) ? projectNames.some((candidate) => posix.matchesGlob(candidate, ref)) : ref in graphNodes));
            })
            .map((entry) => ({
                sourceProject: name,
                message: `${name} implicitDependencies entry ${formatJson(entry)} names no project in the workspace`,
            })),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'targets',
    category: 'consistency',
    description: 'Validates project schemas, executor options, dependsOn targets, parameter-forwarding aggregates, graph edges, implicitDependencies, and cache modes.',
    implementation: ({ tree, projectGraph }) => {
        const { projects } = readProjectsConfigurationFromProjectGraph(projectGraph);
        const normalized = Record.map(projects, (config, projectName) => {
            const outcomes = Record.map(config.targets ?? {}, (target, targetName) => ({ target, resolved: normalizeTarget(target, createTaskId(projectName, targetName, undefined)) }));
            return {
                config: {
                    ...config,
                    ...(config.targets !== undefined && { targets: Record.map(outcomes, ({ target, resolved }) => Result.getOrElse(resolved, () => target)) }),
                },
                invalidTargets: new Set(Record.keys(Record.filter(outcomes, ({ resolved }) => Result.isFailure(resolved)))),
                errors: Record.collect(outcomes, (targetName, { resolved }) => Result.flip(resolved).pipe(Result.map((cause) => ({ sourceProject: projectName, message: `${createTaskId(projectName, targetName, undefined)} ${formatCause(cause)}` })))),
            };
        });
        const executorContext: ExecutorContext = {
            root: tree.root,
            cwd: tree.root,
            isVerbose: false,
            projectGraph,
            projectsConfigurations: { version: 2, projects: Record.map(normalized, Struct.get('config')) },
            nxJsonConfiguration: readNxJson(tree) ?? {},
        };
        const nodes = Record.values(projectGraph.nodes);
        const targets = nodes.flatMap(({ name, data }) => Record.collect(data.targets ?? {}, (target, configuration) => ({ name, target, configuration })));
        const targetNames = Array.dedupe(targets.map(Struct.get('target')));
        const dependsOnEntries = targets.flatMap(({ name, target, configuration }) =>
            (configuration.dependsOn ?? []).map((entry) => {
                const stated = expandDependencyConfigSyntaxSugar(entry, projectGraph, name);
                return { name, target, entry, stated, expanded: normalizeDependencyConfigDefinition(stated, name, projectGraph, targetNames) };
            }),
        );
        const forwardingAggregates = pipe(
            dependsOnEntries,
            Array.filterMap(({ name: owner, target, stated }) => (stated.params === 'forward' && stated.projects === undefined && stated.dependencies !== true && isGlob(stated.target) ? Result.succeed({ owner, aggregate: target, pattern: stated.target }) : Result.failVoid)),
            Array.dedupeWith((left, right) => left.owner === right.owner && left.aggregate === right.aggregate && left.pattern === right.pattern),
            Array.map(({ owner, aggregate, pattern }) => ({ owner, aggregate, pattern, tools: new Set(findMatchingTargetNames(pattern, Record.keys(projectGraph.nodes[owner]?.data.targets ?? {}))) })),
        );
        const activeForwarding = forwardingAggregates.filter(({ owner, aggregate }) => !forwardingAggregates.some((other) => other.owner === owner && other.aggregate !== aggregate && other.tools.has(aggregate)));
        const forwardingNames = new Set(activeForwarding.map(Struct.get('aggregate')));
        const forwardingByKey = Array.groupBy(activeForwarding, ({ owner, aggregate }) => `${owner}\0${aggregate}`);
        const violations = [
            ...Array.filterMap(nodes, ({ name, data }) => (VALIDATE_PROJECT(data) ? Result.failVoid : Result.succeed({ sourceProject: name, message: `${name} ${PROJECT_VALIDATOR.errorsText(VALIDATE_PROJECT.errors)}` }))),
            ...Array.getSuccesses(Record.values(normalized).flatMap(Struct.get('errors'))),
            ...targets
                .filter(({ name, target }) => normalized[name]?.invalidTargets.has(target) !== true)
                .flatMap(({ name, target, configuration }) =>
                    Array.filterMap([undefined, ...Record.keys(configuration.configurations ?? {})], (named) =>
                        Result.try((): unknown => readTargetOptions({ project: name, target, ...(named !== undefined && { configuration: named }) }, executorContext)).pipe(
                            Result.flip,
                            Result.map((cause) => ({ sourceProject: name, message: `${createTaskId(name, target, named)} ${formatCause(cause)}` })),
                        ),
                    ),
                ),
            ...dependsOnEntries
                .filter(({ stated, expanded }) => !expanded.some((selected) => selected.dependencies === true || (stated.projects === undefined && isGlob(stated.target)) || selected.projects.some((held) => selected.target in (projectGraph.nodes[held]?.data.targets ?? {}))))
                .map(({ name, target, entry }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} dependsOn ${formatJson(entry)} names no target, name an existing one or drop it` })),
            ...Array.dedupeWith(
                dependsOnEntries
                    .flatMap(({ name, target, expanded }) => expanded.filter(({ target: depended }) => forwardingNames.has(depended)).map(({ target: depended, projects: owners, dependencies }) => ({ name, target, depended, owners, dependencies })))
                    .flatMap(({ name, target, depended, owners, dependencies }) =>
                        (dependencies === true ? resolveTransitiveOwners(name, depended, projectGraph) : owners).flatMap((owner) =>
                            (forwardingByKey[`${owner}\0${depended}`] ?? []).map(({ pattern }) => ({
                                sourceProject: name,
                                message: `${createTaskId(name, target, undefined)} depends on ${depended}, which forwards run parameters to its tool targets, depend on ${pattern}`,
                            })),
                        ),
                    ),
                (left, right) => left.sourceProject === right.sourceProject && left.message === right.message,
            ),
            ...brokenGraphEdges(projectGraph),
            ...danglingImplicitDependencies(nodes, projectGraph.nodes),
            ...targets
                .filter(({ configuration }) => configuration.cache === true)
                .flatMap(({ name, target, configuration }) => [
                    ...(configuration.continuous === true ? [{ sourceProject: name, message: `${createTaskId(name, target, undefined)} is continuous and cached, drop cache on a continuous target` }] : []),
                    ...(target === 'nx-release-publish' ? [{ sourceProject: name, message: `${createTaskId(name, target, undefined)} is cached, drop cache on a release publish target` }] : []),
                ]),
        ];
        return Promise.resolve({ severity: 'high' as const, details: { violations } });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
