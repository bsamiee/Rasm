import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { type ExecutorContext, joinPathFragments, parseJson, readNxJson, readProjectsConfigurationFromProjectGraph, readTargetOptions } from '@nx/devkit';
import { createTaskId, expandDependencyConfigSyntaxSugar, findMatchingTargetNames, normalizeDependencyConfigDefinition } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Ajv } from 'ajv';
import { Array, Formatter, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import projectSchema from 'nx/schemas/project-schema.json' with { type: 'json' };
import { parse } from 'sh-syntax/sync';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RELEASE_PUBLISH_EXECUTORS = new Set([`${NxWorkspace.library.name}:release-publish`, '@nx/js:release-publish']);
const CLEANER = `${NxWorkspace.library.name}:clean`;
const NOOP_EXECUTOR = 'nx:noop';
const BUILD_TARGET = /^build(?:--|$)/u;
const PACK_TARGET = /^pack(?:--|$)/u;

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

const OutputOptions = Schema.Struct({
    outputPath: Schema.Union([Schema.NonEmptyString, Schema.NonEmptyArray(Schema.NonEmptyString)]).pipe(Schema.optionalKey),
    outputs: Schema.Array(Schema.String).pipe(Schema.optionalKey),
});

const EmptyInputsFix = Schema.Struct({
    kind: Schema.Literal('setEmptyInputs'),
    file: Schema.NonEmptyString,
    path: Schema.NonEmptyArray(Schema.NonEmptyString),
});

const decodeTargetCommands = Schema.decodeUnknownOption(TargetCommands);
const decodePackageTargets = Schema.decodeUnknownOption(PackageTargets);
const decodeProjectTargets = Schema.decodeUnknownOption(ProjectTargets);
const decodeOutputOptions = Schema.decodeUnknownOption(OutputOptions);
const decodeEmptyInputsFix = Schema.decodeUnknownOption(EmptyInputsFix);

// --- [SERVICES] ------------------------------------------------------------------------

const PROJECT_VALIDATOR = new Ajv({ strict: false, allErrors: true });
const VALIDATE_PROJECT = PROJECT_VALIDATOR.compile(projectSchema);

// --- [OPERATIONS] ----------------------------------------------------------------------

const TARGET_SOURCES = [
    { filename: 'package.json', prefix: 'nx.targets', pathPrefix: ['nx', 'targets'] as const, decode: (parsed: unknown) => decodePackageTargets(parsed).pipe(Option.flatMapNullishOr(({ nx }) => nx?.targets)) },
    { filename: 'project.json', prefix: 'targets', pathPrefix: ['targets'] as const, decode: (parsed: unknown) => decodeProjectTargets(parsed).pipe(Option.flatMapNullishOr(Struct.get('targets'))) },
] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'targets',
    category: 'consistency',
    description: 'Validates project schemas, executor options, defaultConfiguration keys, dependsOn targets, continuous/parallelism/cache legality, cached build/pack outputs, clean and aggregate inputs, caching on deterministic check targets, uncached release publishing, and single-command declared targets.',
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
        const targetNameSet = new Set(targetNames);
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
        const declaredTargets = nodes.flatMap(({ name, data: { root } }) =>
            TARGET_SOURCES.flatMap(({ filename, prefix, pathPrefix, decode }) => {
                const file = joinPathFragments(root, filename);
                return Option.fromNullishOr(tree.isFile(file) ? tree.read(file, 'utf-8') : null).pipe(
                    Option.flatMap((text) => Result.getSuccess(Result.try((): unknown => parseJson(text)))),
                    Option.flatMap(decode),
                    Option.map((declared) => Record.collect(declared, (targetName, configuration) => ({ name, file, prefix, pathPrefix, targetName, configuration }))),
                    Option.getOrElse(Array.empty),
                );
            }),
        );
        const declaredByTask = new Map(declaredTargets.map(({ name, file, pathPrefix, targetName }) => [createTaskId(name, targetName, undefined), { file, path: [...pathPrefix, targetName, 'inputs'] as const }] as const));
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
                .filter(({ stated, resolved }) => (stated.projects === undefined ? !targetNameSet.has(stated.target) && findMatchingTargetNames(stated.target, targetNames).length === 0 : resolved.length === 0))
                .map(({ name, target, entry }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} dependsOn ${Formatter.formatJson(entry)} names no target, name an existing one or drop it` })),
            ...targets.filter(({ configuration }) => configuration.continuous === true && configuration.cache === true).map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} sets both continuous: true and cache: true, drop cache on a continuous target` })),
            ...continuousViolations,
            ...targets
                .filter(
                    ({ target, configuration }) =>
                        configuration.cache === true &&
                        configuration.executor !== NOOP_EXECUTOR &&
                        (PACK_TARGET.test(target)
                            ? !(configuration.outputs === undefined ? Option.exists(decodeOutputOptions(configuration.options), ({ outputPath, outputs }) => outputPath !== undefined || (outputs !== undefined && outputs.length > 0)) : configuration.outputs.length > 0)
                            : BUILD_TARGET.test(target) && configuration.outputs === undefined && !Option.exists(decodeOutputOptions(configuration.options), ({ outputPath, outputs }) => outputPath !== undefined || outputs !== undefined)),
                )
                .map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} is cached with empty or missing outputs, declare outputs or disable cache` })),
            ...targets
                .filter(({ target, configuration }) => configuration.cache === true && (target === 'nx-release-publish' || (configuration.executor !== undefined && RELEASE_PUBLISH_EXECUTORS.has(configuration.executor))))
                .map(({ name, target }) => ({ sourceProject: name, message: `${createTaskId(name, target, undefined)} is cached, drop cache on a release publish target` })),
            ...targets
                .filter(({ configuration: { executor, inputs, dependsOn = [] } }) => (executor === CLEANER || (executor === NOOP_EXECUTOR && dependsOn.length === 0)) && inputs?.length !== 0)
                .map(({ name, target, configuration }) => {
                    const id = createTaskId(name, target, undefined);
                    const declared = declaredByTask.get(id);
                    return {
                        sourceProject: name,
                        message: `${id} uses ${configuration.executor} without inputs: [], set inputs: [] so Nx does not hash all external dependencies`,
                        ...(declared !== undefined && { fixGeneratorData: { kind: 'setEmptyInputs', file: declared.file, path: declared.path } }),
                    };
                }),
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
    fixGenerator: (tree, { violations }) => {
        const fixes = Array.groupBy(
            violations.flatMap(({ fixGeneratorData }) => Option.toArray(decodeEmptyInputsFix(fixGeneratorData))),
            Struct.get('file'),
        );
        Record.toEntries(fixes).forEach(([file, entries]) => {
            Option.fromNullishOr(tree.isFile(file) ? tree.read(file, 'utf-8') : null).pipe(
                Option.map((text) =>
                    tree.write(
                        file,
                        NxWorkspace.editJson(
                            text,
                            entries.map(({ path }) => [[...path], []] as const),
                        ),
                    ),
                ),
            );
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
