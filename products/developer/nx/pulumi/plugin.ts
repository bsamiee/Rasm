import { join, posix } from 'node:path';
import { fileURLToPath } from 'node:url';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { createPlugin } from '@rasm/nx/plugin';
import { evaluate } from '@rasm/nx/worker';
import { Array, Cause, Effect, FileSystem, Match, Option, Order, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface ClosureInspection {
    readonly closure: ClosureReply & { readonly loaded: readonly string[] };
    readonly config: {
        readonly inputs: readonly NonNullable<TargetConfiguration['inputs']>[number][];
        readonly tsconfigs: readonly string[];
    };
    readonly installed: readonly string[];
}

interface ProgramInfo extends ClosureInspection {
    readonly file: string;
    readonly root: string;
    readonly projectName: string;
    readonly packageName: string;
    readonly entry: string;
    readonly packages: Record.ReadonlyRecord<string, PulumiPackage>;
    readonly assets: Record.ReadonlyRecord<string, unknown>;
    readonly hasCodegen: boolean;
    readonly hosts: Hosts | undefined;
    readonly compilers: readonly string[];
}

interface HostInfo extends ClosureInspection {
    readonly configFile: string;
    readonly program: ProgramInfo;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST_GLOB = '**/package.json';
const WORKER_SPECIFIER = import.meta.resolve('#/worker');
const WORKER_PATH = fileURLToPath(WORKER_SPECIFIER);
const COMPILER_PACKAGES = ['@typescript/native', '@effect/tsgo', 'typescript'] as const;
const EXPORT_CONDITIONS = ['node', 'import', 'default'] as const;
const RUN_CONFIGURATIONS = { release: { args: '--production' }, converged: { args: '--expect-no-changes' } };

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct(Struct.Record(['codegenTargetName', 'installTargetName', 'deployTargetName', 'dryRunTargetName', 'cleanTargetName', 'upgradeTargetName', 'upgradePulumiTargetName', 'buildTargetName'], Schema.optionalKey(Schema.NonEmptyString)))) {}

class PulumiPackage extends Schema.Opaque<PulumiPackage>()(
    Schema.Struct({
        source: Schema.NonEmptyString,
        version: Schema.NonEmptyString,
        parameters: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
    }),
) {}

class Hosts extends Schema.Opaque<Hosts>()(
    Schema.Struct({
        config: Schema.NonEmptyString,
        buildTargetName: Schema.optionalKey(Schema.NonEmptyString),
    }),
) {}

const PulumiMetadata = Schema.Struct({
    hosts: Schema.optionalKey(Hosts),
    packages: Schema.Record(Schema.NonEmptyString, PulumiPackage).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    assets: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});

const ProjectTargets = Schema.Struct({
    targets: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
});

const PackageManifest = Schema.fromJsonString(
    Schema.Struct({
        name: Schema.optionalKey(Schema.String),
        bin: Schema.optionalKey(Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.String)])),
        main: Schema.optionalKey(Schema.String),
        exports: Schema.optionalKey(Schema.Unknown),
        dependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        devDependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        nx: Schema.optionalKey(
            Schema.Struct({
                targets: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
                metadata: Schema.optionalKey(Schema.Struct({ pulumi: Schema.optionalKey(PulumiMetadata) })),
            }),
        ),
    }),
);

class ClosureReply extends Schema.Opaque<ClosureReply>()(
    Schema.Struct({
        exists: Schema.Boolean,
        needsSelfBuild: Schema.Boolean,
        needsDepBuild: Schema.Boolean,
        packages: Schema.Array(Schema.String),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveConditionTarget = (target: unknown): string | undefined =>
    Match.value(target).pipe(
        Match.when(Predicate.isString, (value) => value),
        Match.when(Predicate.isObject, (record) => EXPORT_CONDITIONS.map((condition) => (condition in record ? resolveConditionTarget(record[condition]) : undefined)).find(Predicate.isNotUndefined)),
        Match.orElse(() => undefined),
    );

const resolveExportEntry = (exportsField: unknown, mainField: string | undefined): string | undefined => resolveConditionTarget(Predicate.isObject(exportsField) && '.' in exportsField ? exportsField['.'] : exportsField) ?? mainField;

const inspectClosure = Effect.fnUntraced(function* ({
    workspaceRoot,
    entry,
    root,
    input,
    codegen,
    seedPackages,
    task,
}: {
    readonly workspaceRoot: string;
    readonly entry: string;
    readonly root: string;
    readonly input: 'production' | 'default';
    readonly codegen: string;
    readonly seedPackages: readonly string[];
    readonly task: Record.ReadonlyRecord<string, unknown>;
}) {
    const closure = yield* evaluate(WORKER_PATH, workspaceRoot, entry, ClosureReply, task);
    const found = evaluate.findPackages(workspaceRoot, entry, seedPackages, closure.loaded);
    const packages = Array.dedupe([...closure.packages, ...found.packages]);
    const config = yield* evaluate.configInputs({ workspaceRoot, root, input, loaded: closure.loaded, packages, codegen });
    return { closure: { ...closure, packages }, config, installed: found.installed };
});

const readManifest = Effect.fnUntraced(function* (workspaceRoot: string, file: string, readJson: createPlugin<Options>['readJson'], readProjectName: createPlugin<Options>['readProjectName']) {
    const fs = yield* FileSystem.FileSystem;
    const root = posix.dirname(file);
    const parsed = yield* fs.readFileString(join(workspaceRoot, file)).pipe(
        Effect.flatMap(Schema.decodeEffect(PackageManifest)),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)),
    );
    const packageName = parsed.name !== undefined && String.isNonEmpty(parsed.name) ? parsed.name : root;
    const siblingTargets = Option.getOrUndefined(readJson(posix.join(root, 'project.json'), ProjectTargets))?.targets;
    const entryCandidate = resolveExportEntry(parsed.exports, parsed.main);
    return {
        file,
        root,
        packageName,
        projectName: readProjectName(root),
        commands: Predicate.isString(parsed.bin) ? [parsed.bin] : Record.values(parsed.bin ?? {}),
        deps: { ...parsed.dependencies, ...parsed.devDependencies },
        exportEntry: entryCandidate === undefined ? undefined : join(workspaceRoot, root, entryCandidate),
        declaredTargets: { ...parsed.nx?.targets, ...siblingTargets },
        pulumi: parsed.nx?.metadata?.pulumi ?? { hosts: undefined, packages: {}, assets: {} },
    };
});

const analyzeProgram = Effect.fnUntraced(function* (
    manifest: Effect.Success<ReturnType<typeof readManifest>>,
    workspaceRoot: string,
    workspacePackages: Record.ReadonlyRecord<string, { readonly root: string; readonly entry?: string | undefined }>,
    codegenName: string,
    input: 'production' | 'default',
): Effect.fn.Return<ProgramInfo, Error> {
    const entry = posix.join(manifest.root, manifest.commands[0] ?? '');
    const inspected = yield* inspectClosure({
        workspaceRoot,
        entry,
        root: manifest.root,
        input,
        codegen: codegenName,
        seedPackages: ['@pulumi/pulumi'],
        task: {
            projectRoot: join(workspaceRoot, manifest.root),
            sdksRoot: join(workspaceRoot, manifest.root, 'sdks'),
            workspacePackages,
        },
    });
    const declaredCompilers = COMPILER_PACKAGES.filter((pkg) => pkg in manifest.deps);
    return {
        file: manifest.file,
        root: manifest.root,
        projectName: manifest.projectName,
        packageName: manifest.packageName,
        entry,
        packages: manifest.pulumi.packages,
        assets: manifest.pulumi.assets,
        hasCodegen: !Record.isEmptyRecord(manifest.pulumi.packages) || codegenName in manifest.declaredTargets,
        hosts: manifest.pulumi.hosts,
        compilers: declaredCompilers.length > 0 ? declaredCompilers : (['typescript'] as const),
        ...inspected,
    };
});

const stripDependentAndExternal = (inputs: readonly NonNullable<TargetConfiguration['inputs']>[number][]) => inputs.filter((item) => !(Predicate.isObject(item) && ('dependentTasksOutputFiles' in item || 'externalDependencies' in item)));

const programCommand = (cwd: string, program: ProgramInfo, args: readonly string[], dependsOn: NonNullable<TargetConfiguration['dependsOn']>, inputs: NonNullable<TargetConfiguration['inputs']>, serial: boolean): TargetConfiguration => ({
    executor: 'nx:run-commands',
    options: { command: ['node', posix.relative(cwd, program.entry), ...args], cwd },
    ...(dependsOn.length > 0 && { dependsOn }),
    ...(serial && { parallelism: false }),
    inputs,
    metadata: { description: `Runs Pulumi program ${program.packageName}` },
});

const buildProgramNode = (program: ProgramInfo, context: Pick<createPlugin<Options>, 'exec' | 'executor' | 'targetName' | 'input'>) => {
    const [codegenName, installName, deployName, buildName] = [context.targetName('codegen'), context.targetName('install'), context.targetName('deploy'), context.targetName('build')];
    const hasPackages = !Record.isEmptyRecord(program.packages);
    const hasAssets = !Record.isEmptyRecord(program.assets);
    const baseInputs = [context.input(program.root), ...stripDependentAndExternal(program.config.inputs), ...(program.closure.packages.length > 0 ? [{ externalDependencies: [...program.closure.packages] }] : [])];
    const builds = [...(program.closure.needsSelfBuild ? [buildName] : []), ...(program.closure.needsDepBuild ? [`^${buildName}`] : [])];
    const codegenDep = program.hasCodegen ? [codegenName] : [];
    const runTarget = (args: readonly string[], dependsOn: NonNullable<TargetConfiguration['dependsOn']>, serial: boolean) => programCommand(program.root, program, args, [...codegenDep, ...dependsOn], baseInputs, serial);
    return {
        projects: {
            [program.root]: {
                clean: {
                    cacheCommands: [['pulumi', 'plugin', 'rm', '--all', '--yes'] as const],
                    metadata: {
                        description: 'Under configuration cache, removes every plugin the Pulumi CLI downloaded, keeping local stacks, backups, and history',
                        help: { command: 'pulumi plugin rm --help', example: { args: [] } },
                    },
                },
                targets: [
                    ...(hasPackages
                        ? [
                              {
                                  verb: 'codegen' as const,
                                  target: {
                                      executor: 'nx:run-commands',
                                      options: {
                                          commands: Record.toEntries(program.packages).flatMap(([name, { source, version, parameters }]) => [
                                              ['pulumi', 'package', 'gen-sdk', `${source}@${version}`, '--language', 'nodejs', '--local', '--out', posix.join('sdks', name), '--', ...parameters],
                                              `cd ${quoteShellArg(posix.join('sdks', name, 'nodejs'))} && node scripts/postinstall.js`,
                                          ]),
                                          cwd: program.root,
                                          parallel: false,
                                      },
                                      cache: true,
                                      inputs: [{ json: '{projectRoot}/package.json', fields: ['nx.metadata.pulumi.packages'] }, { runtime: 'pulumi version' }, { externalDependencies: ['@pulumi/pulumi', '@types/node', ...program.compilers] }],
                                      outputs: ['{projectRoot}/sdks'],
                                      metadata: { description: 'Generates and compiles a Node SDK per nx.metadata.pulumi.packages row into sdks/<name>/nodejs' },
                                  } satisfies TargetConfiguration,
                              },
                          ]
                        : []),
                    ...(hasPackages || hasAssets
                        ? [
                              {
                                  verb: 'upgrade' as const,
                                  tool: 'pulumi',
                                  target: {
                                      executor: context.executor('upgrade'),
                                      parallelism: false,
                                      inputs: [{ json: '{projectRoot}/package.json', fields: ['nx.metadata.pulumi.packages', 'nx.metadata.pulumi.assets'] }],
                                      metadata: {
                                          description: 'Upgrades Pulumi package versions, Terraform provider versions, and GitHub release asset digests in package.json',
                                          help: { command: `${context.exec} nx run --help`, example: { options: { dryRun: true } } },
                                      },
                                  } satisfies TargetConfiguration,
                              },
                          ]
                        : []),
                    { verb: 'install' as const, target: runTarget(['install'], [...builds, `^${installName}`], true) },
                    { verb: 'deploy' as const, target: { ...runTarget(['deploy'], [...builds, `^${deployName}`], true), configurations: RUN_CONFIGURATIONS } },
                    { verb: 'dry-run' as const, target: { ...runTarget(['deploy', '--operation=preview'], [], false), configurations: RUN_CONFIGURATIONS } },
                ],
            },
        },
        sources: Array.dedupe([program.file, posix.join(program.root, 'project.json'), program.entry, ...program.closure.loaded, ...program.config.tsconfigs].map(escapeGlob)),
        installed: program.installed,
    };
};

const buildHostedNode = (file: string, host: HostInfo, context: Pick<createPlugin<Options>, 'targetName' | 'input'>) => {
    const root = posix.dirname(file);
    const { program, configFile, closure, config, installed } = host;
    const [codegenName, installName, deployName] = [context.targetName('codegen'), context.targetName('install'), context.targetName('deploy')];
    const buildName = program.hosts?.buildTargetName ?? context.targetName('build');
    const programProjects = [program.projectName];
    const programInput = context.input(program.root);
    const allExternal = Array.dedupe([...closure.packages, ...program.closure.packages]);
    const sharedInputs: NonNullable<TargetConfiguration['inputs']> = Array.dedupe([
        context.input(root),
        ...stripDependentAndExternal(config.inputs),
        { input: programInput, projects: programProjects },
        { input: programInput, projects: programProjects, dependencies: true },
        ...stripDependentAndExternal(program.config.inputs).filter((item) => item !== `^${programInput}`),
        ...(allExternal.length > 0 ? [{ externalDependencies: allExternal }] : []),
    ]);
    const codegenDep = program.hasCodegen ? [{ projects: programProjects, target: codegenName }] : [];
    const runTarget = (args: readonly string[], dependsOn: NonNullable<TargetConfiguration['dependsOn']>, serial: boolean) => programCommand(root, program, args, [...codegenDep, ...dependsOn], [...sharedInputs, ...(dependsOn.length > 0 ? [{ dependentTasksOutputFiles: '**/*' }] : [])], serial);
    return {
        projects: {
            [root]: {
                targets: [
                    { verb: 'install' as const, target: runTarget(['install'], [buildName, `^${installName}`, { projects: programProjects, target: installName }], true) },
                    { verb: 'deploy' as const, target: { ...runTarget(['deploy'], [buildName, `^${deployName}`, { projects: programProjects, target: deployName }], true), configurations: RUN_CONFIGURATIONS } },
                    { verb: 'dry-run' as const, target: { ...runTarget(['deploy', '--operation=preview'], [], false), configurations: RUN_CONFIGURATIONS } },
                ],
            },
        },
        sources: Array.dedupe([file, configFile, ...closure.loaded, ...config.tsconfigs, program.file, posix.join(program.root, 'project.json'), program.entry, ...program.closure.loaded, ...program.config.tsconfigs].map(escapeGlob)),
        installed: Array.dedupe([...installed, ...program.installed]),
    };
};

const preparePrograms = Effect.fnUntraced(function* (missed: Array.NonEmptyReadonlyArray<string>, { workspaceRoot, configFiles, isProject, input, targetName, readJson, readProjectName, multiGlob }: createPlugin<Options>) {
    const codegenName = targetName('codegen');
    const projectManifests = configFiles.filter((file) => isProject(posix.dirname(file))).toSorted(Order.String);
    const manifests = yield* Effect.forEach(projectManifests, (file) => readManifest(workspaceRoot, file, readJson, readProjectName), { concurrency: 'unbounded' });
    const workspacePackages = Record.fromIterableWith(manifests, ({ packageName, root, exportEntry }) => [packageName, { root: join(workspaceRoot, root), entry: exportEntry }]);
    const programManifests = manifests.filter(({ deps, commands }) => '@pulumi/pulumi' in deps && commands.length === 1);
    const programs = yield* Effect.forEach(programManifests, (manifest) => analyzeProgram(manifest, workspaceRoot, workspacePackages, codegenName, input(manifest.root)), { concurrency: 'unbounded' });
    const programsByFile = new Map(programs.map((program) => [program.file, program] as const));
    const hostingPrograms = programs.filter((program): program is ProgramInfo & { readonly hosts: Hosts } => program.hosts !== undefined);
    const hostConfigGlobs = hostingPrograms.map(({ hosts }) => `**/${escapeGlob(hosts.config)}`);
    const hostMatches =
        hostConfigGlobs.length === 0
            ? []
            : yield* Effect.tryPromise({
                  try: () => multiGlob(hostConfigGlobs),
                  catch: (cause) => new Cause.UnknownError(cause, 'Failed to glob Pulumi hosting configuration files'),
              });
    const matchedFiles = new Set(hostMatches.flat());
    const missedSet = new Set(missed);
    const hostedPairs = manifests
        .filter(({ file }) => missedSet.has(file) && !programsByFile.has(file))
        .flatMap(({ file, root }) => {
            const program = hostingPrograms.find(({ hosts }) => matchedFiles.has(posix.join(root, hosts.config)));
            return program === undefined ? [] : [{ file, root, configFile: posix.join(root, program.hosts.config), program }];
        });
    const hostedEntries = yield* Effect.forEach(
        hostedPairs,
        Effect.fnUntraced(function* ({ file, root, configFile, program }) {
            const inspected = yield* inspectClosure({ workspaceRoot, entry: configFile, root, input: input(root), codegen: codegenName, seedPackages: [], task: { projectRoot: join(workspaceRoot, root), workspacePackages } });
            return [file, { configFile, program, ...inspected } satisfies HostInfo] as const;
        }),
        { concurrency: 'unbounded' },
    );
    return {
        programsByFile,
        hostsByFile: new Map(hostedEntries),
        programManifests: programs.map(Struct.get('file')),
        hostConfigNames: Array.dedupe(hostingPrograms.map(({ hosts }) => hosts.config)),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    worker: WORKER_SPECIFIER,
    glob: MANIFEST_GLOB,
    technology: 'pulumi',
    options: Options,
    prepare: (missed, _options, context) => preparePrograms(missed, context),
    nodes: (file, _options, context, prepared) => {
        const root = posix.dirname(file);
        return context.isProject(root)
            ? Option.fromUndefinedOr(prepared.programsByFile.get(file)).pipe(
                  Option.map((program) => buildProgramNode(program, context)),
                  Option.orElse(() => Option.map(Option.fromUndefinedOr(prepared.hostsByFile.get(file)), (host) => buildHostedNode(file, host, context))),
                  Option.getOrElse(() => ({
                      sources: Array.dedupe([escapeGlob(file), escapeGlob(posix.join(root, 'project.json')), ...prepared.hostConfigNames.map((name) => escapeGlob(posix.join(root, name))), ...prepared.programManifests.map(escapeGlob)]),
                      listings: [MANIFEST_GLOB],
                  })),
              )
            : context.unregistered(root);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
