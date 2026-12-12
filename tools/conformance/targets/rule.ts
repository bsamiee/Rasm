import { createConformanceRule } from '@nx/conformance';
import { escapeGlob, type ExecutorContext, joinPathFragments, parseJson, readNxJson, readProjectsConfigurationFromProjectGraph, readTargetOptions } from '@nx/devkit';
import { createTaskId, expandDependencyConfigSyntaxSugar, normalizeDependencyConfigDefinition } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Ajv } from 'ajv';
import { Array, Formatter, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import projectSchema from 'nx/schemas/project-schema.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const RELEASE_PUBLISH_EXECUTORS = new Set([`${NxWorkspace.library.name}:release-publish`, '@nx/js:release-publish']);
const MULTI_COMMAND = /(?:\r?\n|&&|\|\||;)/u;
const QUOTED_SEGMENT = /"(?:\\.|[^"\\])*"|'[^']*'|\\./gu;

// --- [MODELS] --------------------------------------------------------------------------

const CommandBlock = Schema.Struct({
    command: Schema.optionalKey(Schema.String),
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

// --- [SERVICES] ------------------------------------------------------------------------

const PROJECT_VALIDATOR = new Ajv({ strict: false, allErrors: true });
const VALIDATE_PROJECT = PROJECT_VALIDATOR.compile(projectSchema);

// --- [OPERATIONS] ----------------------------------------------------------------------

const TARGET_SOURCES = [
    { filename: 'package.json', prefix: 'nx.targets', decode: (parsed: unknown) => Schema.decodeUnknownOption(PackageTargets)(parsed).pipe(Option.flatMapNullishOr(({ nx }) => nx?.targets)) },
    { filename: 'project.json', prefix: 'targets', decode: (parsed: unknown) => Schema.decodeUnknownOption(ProjectTargets)(parsed).pipe(Option.flatMapNullishOr(Struct.get('targets'))) },
] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'targets',
    category: 'consistency',
    description: 'Validates project schemas, executor options, defaultConfiguration keys, dependsOn targets, uncached release publishing, and single-command declared targets.',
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
                return Option.fromNullishOr(tree.read(file, 'utf-8')).pipe(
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
                        Result.try((): unknown => readTargetOptions({ project: name, target, ...(named !== undefined && { configuration: named }) }, executorContext)).pipe(
                            Result.flip,
                            Result.map((cause) => ({ sourceProject: name, message: `${createTaskId(name, target, named)} ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` })),
                        ),
                    ),
                ),
            ...targets
                .filter(({ configuration }) => configuration.defaultConfiguration !== undefined && !(configuration.defaultConfiguration in (configuration.configurations ?? {})))
                .map(({ name, target, configuration }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} defaultConfiguration ${Formatter.formatJson(configuration.defaultConfiguration)} is not defined in configurations` })),
            ...dependsOnEntries
                .filter(
                    ({ name, stated }) =>
                        !normalizeDependencyConfigDefinition(stated, name, projectGraph, targetNames).some(
                            (selected) => selected.dependencies === true || (stated.projects === undefined && escapeGlob(stated.target) !== stated.target) || selected.projects.some((held) => selected.target in (projectGraph.nodes[held]?.data.targets ?? {})),
                        ),
                )
                .map(({ name, target, entry }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} dependsOn ${Formatter.formatJson(entry)} names no target, name an existing one or drop it` })),
            ...targets
                .filter(({ target, configuration }) => configuration.cache === true && (target === 'nx-release-publish' || (configuration.executor !== undefined && RELEASE_PUBLISH_EXECUTORS.has(configuration.executor))))
                .map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} is cached, drop cache on a release publish target` })),
            ...declaredTargets
                .filter(({ configuration }) =>
                    Option.exists(Schema.decodeUnknownOption(TargetCommands)(configuration), (target) =>
                        (Predicate.isString(target)
                            ? [target]
                            : [target, ...Array.fromNullishOr(target.options), ...Record.values(target.configurations ?? {})].flatMap(({ command, commands = [] }) => [...Array.fromNullishOr(command), ...commands.flatMap((item) => (Predicate.isString(item) ? [item] : Array.fromNullishOr(item.command)))])
                        ).some((cmd) => MULTI_COMMAND.test(cmd.replaceAll(QUOTED_SEGMENT, ''))),
                    ),
                )
                .map(({ name, file, prefix, targetName }) => ({ sourceProject: name, file, message: `${prefix}.${targetName} contains a multi-command shell string` })),
        ];
        return Promise.resolve({ severity: 'high', details: { violations } });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
