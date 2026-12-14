import { createConformanceRule } from '@nx/conformance';
import { type ExecutorContext, joinPathFragments, parseJson, readNxJson, readProjectsConfigurationFromProjectGraph, readTargetOptions } from '@nx/devkit';
import { createTaskId, expandDependencyConfigSyntaxSugar, normalizeDependencyConfigDefinition } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Ajv } from 'ajv';
import { Array, Formatter, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import projectSchema from 'nx/schemas/project-schema.json' with { type: 'json' };
import { parse } from 'sh-syntax/sync';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RELEASE_PUBLISH_EXECUTORS = new Set([`${NxWorkspace.library.name}:release-publish`, '@nx/js:release-publish']);
const CLEANER = `${NxWorkspace.library.name}:clean`;
const NOOP_EXECUTOR = 'nx:noop';

// --- [MODELS] --------------------------------------------------------------------------

const CommandBlock = Schema.Struct({
    command: Schema.Union([Schema.String, Schema.Array(Schema.String)]).pipe(Schema.optionalKey),
    commands: Schema.Union([Schema.String, Schema.Struct({ command: Schema.optionalKey(Schema.String) })]).pipe(Schema.Array, Schema.optionalKey),
});

const TargetCommands = Schema.Union([
    Schema.String,
    Schema.Struct({
        ...CommandBlock.fields,
        options: Schema.optionalKey(CommandBlock),
        configurations: Schema.Record(Schema.String, CommandBlock).pipe(Schema.optionalKey),
    }),
]);

const ProjectTargets = Schema.Struct({
    targets: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
});

const PackageTargets = Schema.Struct({
    nx: Schema.optionalKey(ProjectTargets),
});

const decodeTargetCommands = Schema.decodeUnknownOption(TargetCommands);
const decodePackageTargets = Schema.decodeUnknownOption(PackageTargets);
const decodeProjectTargets = Schema.decodeUnknownOption(ProjectTargets);

// --- [SERVICES] ------------------------------------------------------------------------

const PROJECT_VALIDATOR = new Ajv({ strict: false, allErrors: true });
const VALIDATE_PROJECT = PROJECT_VALIDATOR.compile(projectSchema);

// --- [OPERATIONS] ----------------------------------------------------------------------

const TARGET_SOURCES = [
    { filename: 'package.json', prefix: 'nx.targets', decode: (parsed: unknown) => decodePackageTargets(parsed).pipe(Option.flatMapNullishOr(({ nx }) => nx?.targets)) },
    { filename: 'project.json', prefix: 'targets', decode: (parsed: unknown) => decodeProjectTargets(parsed).pipe(Option.flatMapNullishOr(Struct.get('targets'))) },
] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'targets',
    category: 'consistency',
    description: 'Validates project schemas, executor options, defaultConfiguration keys, dependsOn targets, clean and aggregate inputs, caching on deterministic check targets, uncached release publishing, and single-command declared targets.',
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
        const dependsOnEntries = targets.flatMap(({ name, target, configuration }) => (configuration.dependsOn ?? []).map((entry) => ({ name, target, entry, stated: expandDependencyConfigSyntaxSugar(entry, projectGraph, name) })));
        const declaredTargets = nodes.flatMap(({ name, data: { root } }) =>
            TARGET_SOURCES.flatMap(({ filename, prefix, decode }) => {
                const file = joinPathFragments(root, filename);
                return Option.fromNullishOr(tree.isFile(file) ? tree.read(file, 'utf-8') : null).pipe(
                    Option.flatMap((text) => Result.getSuccess(Result.try((): unknown => parseJson(text)))),
                    Option.flatMap(decode),
                    Option.map((declared) => Record.collect(declared, (targetName, configuration) => ({ name, file, prefix, targetName, configuration }))),
                    Option.getOrElse(Array.empty),
                );
            }),
        );
        const violations = [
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
                .filter(({ name, stated }) => stated.projects !== undefined && !normalizeDependencyConfigDefinition(stated, name, projectGraph, targetNames).some((selected) => selected.projects.some((held) => Record.has(projectGraph.nodes[held]?.data.targets ?? {}, selected.target))))
                .map(({ name, target, entry }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} dependsOn ${Formatter.formatJson(entry)} names no target, name an existing one or drop it` })),
            ...targets
                .filter(({ target, configuration }) => configuration.cache === true && (target === 'nx-release-publish' || (configuration.executor !== undefined && RELEASE_PUBLISH_EXECUTORS.has(configuration.executor))))
                .map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} is cached, drop cache on a release publish target` })),
            ...targets
                .filter(({ configuration: { executor, inputs, dependsOn = [] } }) => (executor === CLEANER || (executor === NOOP_EXECUTOR && dependsOn.length === 0)) && inputs?.length !== 0)
                .map(({ name, target, configuration }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} uses ${configuration.executor} without inputs: [], set inputs: [] so Nx does not hash all external dependencies` })),
            ...targets
                .filter(({ configuration: { executor, dependsOn = [] } }) => executor === NOOP_EXECUTOR && dependsOn.length > 0)
                .filter(({ configuration: { inputs = [] } }) => !inputs.some(Predicate.hasProperty('externalDependencies')))
                .map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} must declare its tools' inputs and limit externalDependencies for affected selection` })),
            ...targets
                .filter(({ target, configuration }) => (target === 'check' || target.startsWith('check--')) && configuration.executor !== NOOP_EXECUTOR && (configuration.executor !== undefined || configuration.command !== undefined) && configuration.cache !== true)
                .map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} omits cache: true, enable caching on deterministic check targets` })),
            ...declaredTargets.flatMap(({ name, file, prefix, targetName, configuration }) =>
                Option.toArray(decodeTargetCommands(configuration)).flatMap((target) => {
                    const commands = Predicate.isString(target)
                        ? [target]
                        : [target, ...Array.fromNullishOr(target.options), ...Record.values(target.configurations ?? {})].flatMap(({ command, commands: entries = [] }) => [
                              ...Array.fromNullishOr(command).map((entry) => (Predicate.isString(entry) ? entry : entry.join(' '))),
                              ...entries.flatMap((item) => (Predicate.isString(item) ? [item] : Array.fromNullishOr(item.command))),
                          ]);
                    return Array.dedupe(
                        commands.flatMap((command) =>
                            Result.try(() => parse(command)).pipe(
                                Result.match({
                                    onFailure: (cause) => [`does not parse as shell, ${Error.isError(cause) ? cause.message : Formatter.format(cause)}`],
                                    onSuccess: ({ stmts }) => (stmts.length > 1 || stmts.some(({ cmd }) => cmd?.type === 'BinaryCmd') ? ['contains a multi-command shell string'] : []),
                                }),
                            ),
                        ),
                    ).map((reason) => ({ sourceProject: name, file, message: `${prefix}.${targetName} ${reason}` }));
                }),
            ),
        ];
        return Promise.resolve({ severity: 'high', details: { violations } });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
