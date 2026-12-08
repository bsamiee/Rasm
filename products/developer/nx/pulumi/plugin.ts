import { join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Dependencies } from '@rasm/nx/dependencies';
import { paths } from '@rasm/nx/paths';
import { createPlugin } from '@rasm/nx/plugin';
import { evaluate } from '@rasm/nx/worker';
import { Array, Cause, Effect, FileSystem, Match, Option, Order, Predicate, Record, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST_GLOB = '**/package.json';
const RUN_CONFIGURATIONS = { release: { args: '--production' }, converged: { args: '--expect-no-changes' } };

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct({})) {}

const PackageManifest = Schema.fromJsonString(
    Schema.Struct({
        name: Schema.optionalKey(Schema.String),
        bin: Schema.optionalKey(Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.String)])),
        main: Schema.optionalKey(Schema.String),
        exports: Schema.optionalKey(Schema.Unknown),
        ...Dependencies.fields,
        nx: Schema.Struct({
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

const Commands = Schema.Struct({ name: Schema.String, bin: Schema.optionalKey(Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.String)])) });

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
    seedPackages,
    task,
}: {
    readonly workspaceRoot: string;
    readonly entry: string;
    readonly root: string;
    readonly input: 'production' | 'default';
    readonly seedPackages: readonly string[];
    readonly task: Record.ReadonlyRecord<string, unknown>;
}) {
    const closure = yield* evaluate({ worker: import.meta.resolve('#/worker'), reply: ClosureReply, source: { workspaceRoot, file: entry }, task });
    const found = evaluate.findPackages({ workspaceRoot, file: entry, specifiers: seedPackages, loaded: closure.loaded });
    const packages = Array.dedupe([...closure.packages, ...found.packages]);
    const config = yield* evaluate.configInputs({ workspaceRoot, root, input, loaded: closure.loaded, packages });
    return { closure: { ...closure, packages }, config, installed: found.installed };
});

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
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, configFiles, isProject, input, targetName, readJson, readProjectName, readDeclaredTargets, glob } = context;
        const manifests = yield* Effect.forEach(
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
                        onSuccess: ({ name, bin, main, exports, nx, ...declared }) => ({
                            file,
                            root,
                            packageName: Option.fromUndefinedOr(name).pipe(
                                Option.filter(String.isNonEmpty),
                                Option.getOrElse(() => root),
                            ),
                            projectName: readProjectName(root),
                            commands: Predicate.isString(bin) ? [bin] : Record.values(bin ?? {}),
                            deps: Dependencies.names(declared, ['dependencies', 'devDependencies']),
                            exportEntry: UndefinedOr.map(resolveConditionTarget(Predicate.isObject(exports) && '.' in exports ? exports['.'] : exports) ?? main, (entry) => join(workspaceRoot, root, entry)),
                            declaredTargets: readDeclaredTargets(root),
                            pulumi: nx.metadata.pulumi,
                        }),
                    }),
                ),
            { concurrency: 'unbounded' },
        );
        const workspacePackages = Record.fromIterableWith(manifests, ({ packageName, root, exportEntry }) => [packageName, { root: join(workspaceRoot, root), entry: exportEntry }]);
        const programs = yield* Effect.forEach(
            manifests
                .filter(({ deps, commands }) => deps.includes('@pulumi/pulumi') && commands.length === 1)
                .map((manifest) => ({
                    ...manifest,
                    entry: posix.join(manifest.root, manifest.commands[0] ?? ''),
                    compilers: Array.findFirst(paths.ancestorsOrSelf(manifest.root), (folder) => {
                        const at = join(workspaceRoot, folder, 'package.json');
                        const providers = Option.match(readJson(at, Dependencies), { onNone: Array.empty, onSome: (held) => Dependencies.names(held, ['dependencies', 'devDependencies']) })
                            .flatMap((name) =>
                                Option.fromUndefinedOr(paths.findManifest(name, at)).pipe(
                                    Option.flatMap((installed) => Option.map(readJson(installed, Commands), (stated) => ({ name, installed, stated }))),
                                    Option.toArray,
                                ),
                            )
                            .filter(({ stated }) => (Predicate.isString(stated.bin) ? posix.basename(stated.name) === 'tsc' : Record.has(stated.bin ?? {}, 'tsc')));
                        return Option.liftPredicate(providers, Array.isReadonlyArrayNonEmpty);
                    }).pipe(Option.getOrElse(Array.empty)),
                })),
            ({ file, root, projectName, packageName, entry, compilers, declaredTargets, pulumi }) =>
                Effect.map(inspectClosure({ workspaceRoot, entry, root, input: input(root), seedPackages: ['@pulumi/pulumi'], task: { projectRoot: join(workspaceRoot, root), sdksRoot: join(workspaceRoot, root, 'sdks'), workspacePackages } }), (inspected) => ({
                    ...pulumi,
                    ...inspected,
                    installed: Array.dedupe([...inspected.installed, ...compilers.map(Struct.get('installed'))]),
                    file,
                    root,
                    projectName,
                    packageName,
                    entry,
                    hasCodegen: !Record.isEmptyRecord(pulumi.packages) || targetName('codegen') in declaredTargets,
                    compilers,
                })),
            { concurrency: 'unbounded' },
        );
        const programsByFile = new Map(programs.map((program) => [program.file, program] as const));
        const hosting = programs.flatMap((program) => Array.fromNullishOr(program.hosts).map((hosts) => ({ program, hosts })));
        const matched = yield* glob(hosting.map(({ hosts }) => `**/${escapeGlob(hosts.config)}`)).pipe(
            Effect.when(Effect.succeed(Array.isReadonlyArrayNonEmpty(hosting))),
            Effect.map((globbed) => new Set(Option.getOrElse(globbed, Array.empty).flat())),
        );
        const hostsByFile = new Map(
            yield* Effect.forEach(
                manifests
                    .filter(({ file }) => missed.includes(file) && !programsByFile.has(file))
                    .flatMap(({ file, root }) => Array.fromNullishOr(hosting.find(({ hosts }) => matched.has(posix.join(root, hosts.config)))).map(({ program, hosts }) => ({ file, root, configFile: posix.join(root, hosts.config), program }))),
                ({ file, root, configFile, program }) => Effect.map(inspectClosure({ workspaceRoot, entry: configFile, root, input: input(root), seedPackages: [], task: { projectRoot: join(workspaceRoot, root), workspacePackages } }), (inspected) => [file, { configFile, program, ...inspected }] as const),
                { concurrency: 'unbounded' },
            ),
        );
        const hostConfigNames = Array.dedupe(hosting.map(({ hosts }) => hosts.config));
        return (file: string) => {
            const root = posix.dirname(file);
            return context.isProject(root)
                ? Option.fromUndefinedOr(programsByFile.get(file)).pipe(
                      Option.map((program) => {
                          const [codegenName, installName, deployName, buildName] = [context.targetName('codegen'), context.targetName('install'), context.targetName('deploy'), context.targetName('build')];
                          const hasPackages = !Record.isEmptyRecord(program.packages);
                          const hasAssets = !Record.isEmptyRecord(program.assets);
                          const baseInputs = [context.input(program.root), ...program.config.inputs];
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
                                                            inputs: [{ json: '{projectRoot}/package.json', fields: ['nx.metadata.pulumi.packages'] }, { runtime: 'pulumi version' }, { externalDependencies: ['@pulumi/pulumi', '@types/node', ...program.compilers.map(Struct.get('name'))] }],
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
                                                                help: { command: `${context.exec()} nx run --help`, example: { options: { dryRun: true } } },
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
                              sources: Array.dedupe([program.file, program.entry, ...program.closure.loaded, ...program.config.tsconfigs].map(escapeGlob)),
                              installed: program.installed,
                          };
                      }),
                      Option.orElse(() =>
                          Option.map(Option.fromUndefinedOr(hostsByFile.get(file)), (host) => {
                              const { program, configFile, closure, config, installed } = host;
                              const [codegenName, installName, deployName] = [context.targetName('codegen'), context.targetName('install'), context.targetName('deploy')];
                              const buildName = program.hosts?.buildTargetName ?? context.targetName('build');
                              const programProjects = [program.projectName];
                              const programInput = context.input(program.root);
                              const sharedInputs = context.joinInputs([context.input(root), ...config.inputs, { input: programInput, projects: programProjects }, { input: programInput, projects: programProjects, dependencies: true }, ...program.config.inputs.filter((item) => item !== `^${programInput}`)]);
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
                          sources: Array.dedupe([escapeGlob(file), escapeGlob(posix.join(root, 'project.json')), ...hostConfigNames.map((name) => escapeGlob(posix.join(root, name))), ...programs.map(Struct.get('file')).map(escapeGlob)]),
                          listings: [MANIFEST_GLOB],
                      })),
                  )
                : context.unregistered(root);
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
