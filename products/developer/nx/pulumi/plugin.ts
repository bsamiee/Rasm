import { join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { createPlugin } from '@rasm/nx/plugin';
import { evaluate } from '@rasm/nx/worker';
import { Array, Cause, Effect, FileSystem, Function, Match, Option, Order, Predicate, Record, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST_GLOB = '**/package.json';
const RUN_CONFIGURATIONS = { release: { args: '--production' }, converged: { args: '--expect-no-changes' } };

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct(Struct.Record(['codegenTargetName', 'installTargetName', 'deployTargetName', 'dryRunTargetName', 'cleanTargetName', 'upgradeTargetName', 'upgradePulumiTargetName', 'buildTargetName'], Schema.optionalKey(Schema.NonEmptyString)))) {}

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
        nx: Schema.Struct({
            ...ProjectTargets.fields,
            metadata: Schema.Struct({
                pulumi: Schema.Struct({
                    hosts: Schema.optionalKey(Schema.Struct({ config: Schema.NonEmptyString, buildTargetName: Schema.optionalKey(Schema.NonEmptyString) })),
                    packages: Schema.Record(Schema.NonEmptyString, Schema.Struct({ source: Schema.NonEmptyString, version: Schema.NonEmptyString, parameters: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
                    assets: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
                }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
            }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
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
        Match.when(Predicate.isObject, (record) => (['node', 'import', 'default'] as const).map((condition) => (condition in record ? resolveConditionTarget(record[condition]) : undefined)).find(Predicate.isNotUndefined)),
        Match.orElse(() => undefined),
    );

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
    const closure = yield* evaluate({ worker: import.meta.resolve('#/worker'), reply: ClosureReply, source: { workspaceRoot, file: entry }, task });
    const found = evaluate.findPackages({ workspaceRoot, file: entry, specifiers: seedPackages, loaded: closure.loaded });
    const packages = Array.dedupe([...closure.packages, ...found.packages]);
    const config = yield* evaluate.configInputs({ workspaceRoot, root, input, loaded: closure.loaded, packages, codegen });
    return { closure: { ...closure, packages }, config, installed: found.installed };
});

const stripDependentAndExternal = (inputs: readonly NonNullable<TargetConfiguration['inputs']>[number][]) => inputs.filter((item) => !(Predicate.isObject(item) && ('dependentTasksOutputFiles' in item || 'externalDependencies' in item)));

const programCommand = ({
    cwd,
    program,
    args,
    dependsOn,
    inputs,
    serial,
}: {
    readonly cwd: string;
    readonly program: { readonly entry: string; readonly packageName: string };
    readonly args: readonly string[];
    readonly dependsOn: NonNullable<TargetConfiguration['dependsOn']>;
    readonly inputs: NonNullable<TargetConfiguration['inputs']>;
    readonly serial: boolean;
}): TargetConfiguration => ({
    executor: 'nx:run-commands',
    options: { command: ['node', posix.relative(cwd, program.entry), ...args], cwd },
    ...(dependsOn.length > 0 && { dependsOn }),
    ...(serial && { parallelism: false }),
    inputs,
    metadata: { description: `Runs Pulumi program ${program.packageName}` },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: MANIFEST_GLOB,
    technology: 'pulumi',
    options: Options,
    prepare: (missed, { workspaceRoot, configFiles, isProject, input, targetName, readJson, readProjectName, glob }) =>
        Effect.forEach(
            configFiles
                .toSorted(Order.String)
                .map((file) => ({ file, root: posix.dirname(file) }))
                .filter(({ root }) => isProject(root)),
            ({ file, root }) =>
                FileSystem.FileSystem.pipe(
                    Effect.flatMap((fs) => fs.readFileString(join(workspaceRoot, file))),
                    Effect.flatMap(Schema.decodeEffect(PackageManifest)),
                    Effect.mapBoth({
                        onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not decode`),
                        onSuccess: ({ name, bin, main, exports, dependencies, devDependencies, nx }) => ({
                            file,
                            root,
                            packageName: Option.fromUndefinedOr(name).pipe(
                                Option.filter(String.isNonEmpty),
                                Option.getOrElse(() => root),
                            ),
                            projectName: readProjectName(root),
                            commands: Predicate.isString(bin) ? [bin] : Record.values(bin ?? {}),
                            deps: { ...dependencies, ...devDependencies },
                            exportEntry: UndefinedOr.map(resolveConditionTarget(Predicate.isObject(exports) && '.' in exports ? exports['.'] : exports) ?? main, (entry) => join(workspaceRoot, root, entry)),
                            declaredTargets: { ...nx.targets, ...Option.getOrUndefined(readJson(posix.join(root, 'project.json'), ProjectTargets))?.targets },
                            pulumi: nx.metadata.pulumi,
                        }),
                    }),
                ),
            { concurrency: 'unbounded' },
        ).pipe(
            Effect.bindTo('manifests'),
            Effect.let('workspacePackages', ({ manifests }) => Record.fromIterableWith(manifests, ({ packageName, root, exportEntry }) => [packageName, { root: join(workspaceRoot, root), entry: exportEntry }])),
            Effect.bind('programs', ({ manifests, workspacePackages }) =>
                Effect.forEach(
                    manifests
                        .filter(({ deps, commands }) => '@pulumi/pulumi' in deps && commands.length === 1)
                        .map((manifest) => ({
                            ...manifest,
                            entry: posix.join(manifest.root, manifest.commands[0] ?? ''),
                            compilers: Array.match(
                                ['@typescript/native', '@effect/tsgo', 'typescript'].filter((name) => name in manifest.deps),
                                { onEmpty: () => ['typescript'], onNonEmpty: Function.identity },
                            ),
                        })),
                    ({ file, root, projectName, packageName, entry, compilers, declaredTargets, pulumi }) =>
                        Effect.map(inspectClosure({ workspaceRoot, entry, root, input: input(root), codegen: targetName('codegen'), seedPackages: ['@pulumi/pulumi'], task: { projectRoot: join(workspaceRoot, root), sdksRoot: join(workspaceRoot, root, 'sdks'), workspacePackages } }), (inspected) => ({
                            ...pulumi,
                            ...inspected,
                            file,
                            root,
                            projectName,
                            packageName,
                            entry,
                            hasCodegen: !Record.isEmptyRecord(pulumi.packages) || targetName('codegen') in declaredTargets,
                            compilers,
                        })),
                    { concurrency: 'unbounded' },
                ),
            ),
            Effect.let('programsByFile', ({ programs }) => new Map(programs.map((program) => [program.file, program] as const))),
            Effect.let('hosting', ({ programs }) => programs.flatMap((program) => Array.fromNullishOr(program.hosts).map((hosts) => ({ program, hosts })))),
            Effect.bind('matched', ({ hosting }) =>
                glob(hosting.map(({ hosts }) => `**/${escapeGlob(hosts.config)}`)).pipe(
                    Effect.when(Effect.succeed(Array.isReadonlyArrayNonEmpty(hosting))),
                    Effect.map((globbed) => new Set(Option.getOrElse(globbed, Array.empty).flat())),
                ),
            ),
            Effect.bind('hosted', ({ manifests, programsByFile, workspacePackages, hosting, matched }) =>
                Effect.forEach(
                    manifests
                        .filter(({ file }) => missed.includes(file) && !programsByFile.has(file))
                        .flatMap(({ file, root }) => Array.fromNullishOr(hosting.find(({ hosts }) => matched.has(posix.join(root, hosts.config)))).map(({ program, hosts }) => ({ file, root, configFile: posix.join(root, hosts.config), program }))),
                    ({ file, root, configFile, program }) =>
                        Effect.map(inspectClosure({ workspaceRoot, entry: configFile, root, input: input(root), codegen: targetName('codegen'), seedPackages: [], task: { projectRoot: join(workspaceRoot, root), workspacePackages } }), (inspected) => [file, { configFile, program, ...inspected }] as const),
                    { concurrency: 'unbounded' },
                ),
            ),
            Effect.map(({ programs, programsByFile, hosting, hosted }) => ({
                programsByFile,
                hostsByFile: new Map(hosted),
                programManifests: programs.map(Struct.get('file')),
                hostConfigNames: Array.dedupe(hosting.map(({ hosts }) => hosts.config)),
            })),
        ),
    nodes: (file, context, prepared) => {
        const root = posix.dirname(file);
        return context.isProject(root)
            ? Option.fromUndefinedOr(prepared.programsByFile.get(file)).pipe(
                  Option.map((program) => {
                      const [codegenName, installName, deployName, buildName] = [context.targetName('codegen'), context.targetName('install'), context.targetName('deploy'), context.targetName('build')];
                      const hasPackages = !Record.isEmptyRecord(program.packages);
                      const hasAssets = !Record.isEmptyRecord(program.assets);
                      const baseInputs = [context.input(program.root), ...stripDependentAndExternal(program.config.inputs), ...(program.closure.packages.length > 0 ? [{ externalDependencies: [...program.closure.packages] }] : [])];
                      const builds = [...(program.closure.needsSelfBuild ? [buildName] : []), ...(program.closure.needsDepBuild ? [`^${buildName}`] : [])];
                      const codegenDep = program.hasCodegen ? [codegenName] : [];
                      const runTarget = (args: readonly string[], dependsOn: NonNullable<TargetConfiguration['dependsOn']>, serial: boolean) => programCommand({ cwd: program.root, program, args, dependsOn: [...codegenDep, ...dependsOn], inputs: baseInputs, serial });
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
                  }),
                  Option.orElse(() =>
                      Option.map(Option.fromUndefinedOr(prepared.hostsByFile.get(file)), (host) => {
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
                          const runTarget = (args: readonly string[], dependsOn: NonNullable<TargetConfiguration['dependsOn']>, serial: boolean) =>
                              programCommand({ cwd: root, program, args, dependsOn: [...codegenDep, ...dependsOn], inputs: [...sharedInputs, ...(dependsOn.length > 0 ? [{ dependentTasksOutputFiles: '**/*' }] : [])], serial });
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
                      }),
                  ),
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
