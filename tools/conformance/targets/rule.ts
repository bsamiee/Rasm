import { createRequire } from 'node:module';
import { createConformanceRule } from '@nx/conformance';
import { escapeGlob, type ExecutorContext, type ProjectGraph, readNxJson, readProjectsConfigurationFromProjectGraph, readTargetOptions } from '@nx/devkit';
import { createTaskId, expandDependencyConfigSyntaxSugar, normalizeDependencyConfigDefinition } from '@nx/devkit/internal';
import { Ajv } from 'ajv';
import { Array, Formatter, Record, Result, Schema, Struct } from 'effect';

// --- [SERVICES] ------------------------------------------------------------------------

const PROJECT_VALIDATOR = new Ajv({ strict: false, allErrors: true });
const VALIDATE_PROJECT = PROJECT_VALIDATOR.compile(Result.getOrThrow(Schema.decodeUnknownResult(Schema.Record(Schema.String, Schema.Unknown))(createRequire(import.meta.url)('nx/schemas/project-schema.json'))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isGlob = (pattern: string) => escapeGlob(pattern) !== pattern;

const formatCause = (cause: unknown) => (Error.isError(cause) ? cause.message : Formatter.format(cause));

const brokenGraphEdges = ({ nodes, dependencies, externalNodes = {} }: ProjectGraph) =>
    Record.toEntries(dependencies).flatMap(([source, edges]) =>
        edges
            .filter(({ target }) => !(target in nodes) && !(target in externalNodes))
            .map(({ target }) => ({
                sourceProject: source,
                message: `${source} depends on ${target}, which no project or external node in the workspace graph provides`,
            })),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'targets',
    category: 'consistency',
    description: 'Validates project schemas, executor options, dependsOn targets, graph edges, and release publish caching.',
    implementation: ({ tree, projectGraph }) => {
        const executorContext: ExecutorContext = {
            root: tree.root,
            cwd: tree.root,
            isVerbose: false,
            projectGraph,
            projectsConfigurations: readProjectsConfigurationFromProjectGraph(projectGraph),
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
        const violations = [
            ...Array.filterMap(nodes, ({ name, data }) => (VALIDATE_PROJECT(data) ? Result.failVoid : Result.succeed({ sourceProject: name, message: `${name} ${PROJECT_VALIDATOR.errorsText(VALIDATE_PROJECT.errors)}` }))),
            ...targets.flatMap(({ name, target, configuration }) =>
                Array.filterMap([undefined, ...Record.keys(configuration.configurations ?? {})], (named) =>
                    Result.try((): unknown => readTargetOptions({ project: name, target, ...(named !== undefined && { configuration: named }) }, executorContext)).pipe(
                        Result.flip,
                        Result.map((cause) => ({ sourceProject: name, message: `${createTaskId(name, target, named)} ${formatCause(cause)}` })),
                    ),
                ),
            ),
            ...dependsOnEntries
                .filter(({ stated, expanded }) => !expanded.some((selected) => selected.dependencies === true || (stated.projects === undefined && isGlob(stated.target)) || selected.projects.some((held) => selected.target in (projectGraph.nodes[held]?.data.targets ?? {}))))
                .map(({ name, target, entry }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} dependsOn ${Formatter.formatJson(entry)} names no target, name an existing one or drop it` })),
            ...brokenGraphEdges(projectGraph),
            ...targets.filter(({ target, configuration }) => target === 'nx-release-publish' && configuration.cache === true).map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} is cached, drop cache on a release publish target` })),
        ];
        return Promise.resolve({ severity: 'high' as const, details: { violations } });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
