import { join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { evaluate } from '@rasm/nx/evaluate';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, FileSystem, Option, Order, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { PulumiProject } from '#/project';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUNS = {
    install: { args: ['install'], afterBuild: true, released: false, describe: (stacks: string) => `Applies ${stacks} on the local machine` },
    deploy: { args: ['deploy'], afterBuild: true, released: true, parallelism: false, describe: (stacks: string) => `Applies ${stacks} in the cloud` },
    'dry-run': {
        args: ['deploy', '--operation=preview'],
        afterBuild: false,
        released: true,
        describe: (stacks: string) => `Previews ${stacks} in the cloud, failing on any change once the stack's last update ran at the clean HEAD`,
    },
};
const RUN_TARGETS = Struct.keys(RUNS);

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct({})) {}

const Commands = Schema.Struct({ name: Schema.String, bin: Schema.optionalKey(Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.String)])) });

const PackageManifest = Schema.fromJsonString(
    Schema.Struct({
        ...Struct.pick(Commands.fields, ['bin']),
        name: Schema.optionalKey(Schema.String),
        ...NxWorkspace.Dependencies.fields,
        nx: Schema.Struct({
            metadata: Schema.Struct({
                pulumi: Schema.Struct({
                    hosts: Schema.optionalKey(Schema.Struct({ config: Schema.NonEmptyString, buildTargetName: Schema.optionalKey(Schema.NonEmptyString) })),
                    codegenTargets: Schema.Literals(RUN_TARGETS).pipe(Schema.Array, Schema.optionalKey),
                    assets: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
                }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
            }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }),
);

const ClosureReply = Schema.Struct({ needsSelfBuild: Schema.Boolean, needsDepBuild: Schema.Boolean, packages: Schema.Array(Schema.String) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/package.json',
    technology: 'pulumi',
    options: Options,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, configFiles, isProject, input, targetName, targetGlob, readJson, readProjectName, readDeclaredTargets, glob } = context;
        const manifests = yield* Effect.forEach(
            configFiles
                .toSorted(Order.String)
                .map((file) => ({ file, root: posix.dirname(file) }))
                .filter(({ root }) => isProject(root)),
            ({ file, root }) =>
                Effect.gen(function* () {
                    const fs = yield* FileSystem.FileSystem;
                    const project = join(workspaceRoot, root, PulumiProject.file);
                    const manifest = yield* Effect.flatMap(fs.readFileString(join(workspaceRoot, file)), Schema.decodeEffect(PackageManifest));
                    const pulumi = yield* Effect.flatMap(fs.exists(project), (exists) => (exists ? fs.readFileString(project).pipe(Effect.flatMap(Schema.decodeEffect(PulumiProject.Document)), Effect.asSome) : Effect.succeedNone));
                    return { ...manifest, file, root, pulumi };
                }).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${root} package.json or ${PulumiProject.file} does not decode`))),
            { concurrency: 'unbounded' },
        );
        const workspacePackages = Record.fromEntries(manifests.flatMap(({ name, root }) => Array.fromNullishOr(name).map((held) => [held, join(workspaceRoot, root)] as const)));
        const jsonCache: NonNullable<Parameters<typeof NxWorkspace.readTsconfigEmit>[2]> = new Map();
        const inspect = Effect.fnUntraced(function* (root: string, entry: string, { seeds = [], generated = [], ...task }: { readonly seeds?: readonly string[]; readonly sdksRoot?: string; readonly generated?: readonly string[] } = {}) {
            const projectRoot = join(workspaceRoot, root);
            const closure = yield* evaluate({ worker: import.meta.resolve('#/worker'), reply: ClosureReply, source: { workspaceRoot, file: entry }, task: { ...task, projectRoot, workspacePackages, generated } });
            const found = NxWorkspace.findPackages({ workspaceRoot, file: entry, specifiers: seeds, loaded: closure.loaded, ...(generated.length > 0 && { generated: { root: projectRoot, names: generated } }) });
            const config = yield* NxWorkspace.configInputs({ workspaceRoot, root, input: input(root), loaded: closure.loaded, packages: Array.dedupe([...closure.packages, ...found.packages]), jsonCache });
            return { closure, config, installed: found.installed };
        });
        const programCandidates = manifests.flatMap(({ bin, nx, pulumi, ...manifest }) => {
            const commands = Predicate.isString(bin) ? [bin] : Record.values(bin ?? {});
            return Option.isSome(pulumi) && Predicate.isTupleOf(commands, 1)
                ? [
                      {
                          ...manifest,
                          ...nx.metadata.pulumi,
                          ...pulumi.value,
                          project: posix.join(manifest.root, PulumiProject.file),
                          entry: posix.join(manifest.root, commands[0]),
                          projectName: readProjectName(manifest.root),
                          codegenTargets: new Set(!Record.isEmptyRecord(pulumi.value.packages) || targetName('codegen') in readDeclaredTargets(manifest.root) ? (nx.metadata.pulumi.codegenTargets ?? RUN_TARGETS) : []),
                      },
                  ]
                : [];
        });
        const requested = new Set(missed);
        const programFiles = new Set(programCandidates.map(Struct.get('file')));
        const hosting = programCandidates.flatMap((program) => Array.fromNullishOr(program.hosts).map((hosts) => ({ program, hosts })));
        const matched = yield* (Array.isReadonlyArrayNonEmpty(hosting) ? Effect.asSome(glob(hosting.map(({ hosts }) => `**/${escapeGlob(hosts.config)}`))) : Effect.succeedNone).pipe(Effect.map((globbed) => new Set(Option.getOrElse(globbed, Array.empty).flat())));
        const hostedCandidates = manifests
            .filter(({ file }) => requested.has(file) && !programFiles.has(file))
            .flatMap(({ file, root }) =>
                Array.fromNullishOr(hosting.find(({ hosts }) => matched.has(posix.join(root, hosts.config)))).map(({ program, hosts }) => {
                    const tsEmit = NxWorkspace.readTsconfigEmit(workspaceRoot, root, jsonCache);
                    const hasVite = NxWorkspace.hasConfig(join(workspaceRoot, root), 'vite');
                    const defaultBuild = targetName('build');
                    const requestedBuild = hosts.buildTargetName ?? defaultBuild;
                    return {
                        file,
                        root,
                        configFile: posix.join(root, hosts.config),
                        program,
                        buildName: requestedBuild === defaultBuild && tsEmit.emitting && hasVite ? targetName('build', 'vite') : requestedBuild,
                        tsEmit,
                    };
                }),
            );
        const neededFiles = new Set([...missed, ...hostedCandidates.map(({ program }) => program.file)]);
        const programs = new Map(
            yield* Effect.forEach(
                programCandidates.filter(({ file }) => neededFiles.has(file)),
                Effect.fnUntraced(function* ({ root, entry, ...program }) {
                    const compilers = Array.findFirst(NxWorkspace.ancestorsOrSelf(root), (folder) => {
                        const at = join(workspaceRoot, folder, 'package.json');
                        const providers = Option.match(readJson(at, NxWorkspace.Dependencies), { onNone: Array.empty, onSome: (held) => NxWorkspace.Dependencies.names(held, ['dependencies', 'devDependencies']) })
                            .flatMap((name) =>
                                Option.fromUndefinedOr(NxWorkspace.findManifest(name, at)).pipe(
                                    Option.flatMap((installed) => Option.map(readJson(installed, Commands), (stated) => ({ name, installed, stated }))),
                                    Option.toArray,
                                ),
                            )
                            .filter(({ stated }) => (Predicate.isString(stated.bin) ? posix.basename(stated.name) === 'tsc' : Record.has(stated.bin ?? {}, 'tsc')));
                        return Option.liftPredicate(providers, Array.isReadonlyArrayNonEmpty);
                    }).pipe(Option.getOrElse(Array.empty));
                    const sdkPaths = new Set(Record.keys(program.packages).map((name) => posix.join(PulumiProject.sdks, name, PulumiProject.language)));
                    const generated = Array.dedupe(Struct.keys(NxWorkspace.Dependencies.fields).flatMap((section) => Record.keys(Record.filter(program[section], (range) => range.startsWith('link:') && sdkPaths.has(NxWorkspace.normalizeRoot(range.slice('link:'.length)))))));
                    const inspected = yield* inspect(root, entry, { seeds: ['@pulumi/pulumi'], sdksRoot: join(workspaceRoot, root, PulumiProject.sdks), generated });
                    return [
                        program.file,
                        {
                            ...program,
                            ...inspected,
                            root,
                            entry,
                            compilers,
                            installed: Array.dedupe([...inspected.installed, ...compilers.map(Struct.get('installed'))]),
                        },
                    ] as const;
                }),
                { concurrency: 'unbounded' },
            ),
        );
        const hosted = yield* Effect.forEach(
            hostedCandidates,
            (host) => UndefinedOr.match(programs.get(host.program.file), { onUndefined: () => Effect.die(`missing program for ${host.program.file}`), onDefined: (program) => Effect.map(inspect(host.root, host.configFile), (inspected) => ({ ...host, ...inspected, program })) }),
            { concurrency: 'unbounded' },
        );
        const runs = (
            program: NonNullable<ReturnType<(typeof programs)['get']>>,
            {
                root,
                stacks,
                inputs,
                codegen,
                before,
                after,
                ordered,
                configurations,
            }: {
                readonly root: string;
                readonly stacks: string;
                readonly inputs: NonNullable<TargetConfiguration['inputs']>;
                readonly codegen: NonNullable<TargetConfiguration['dependsOn']>[number];
                readonly before: NonNullable<TargetConfiguration['dependsOn']>;
                readonly after: (verb: keyof typeof RUNS) => NonNullable<TargetConfiguration['dependsOn']>;
                readonly ordered: NonNullable<TargetConfiguration['inputs']>;
                readonly configurations?: NonNullable<TargetConfiguration['configurations']>;
            },
        ) =>
            Record.collect(RUNS, (verb, { args, afterBuild, released, describe, ...configured }) => {
                const dependsOn = [...(program.codegenTargets.has(verb) ? [codegen] : []), ...before, ...(afterBuild ? after(verb) : [])];
                return {
                    verb,
                    target: {
                        executor: 'nx:run-commands',
                        options: { command: ['node', posix.relative(root, program.entry), ...args].map(quoteShellArg).join(' '), cwd: root },
                        cache: false,
                        ...(dependsOn.length > 0 && { dependsOn }),
                        inputs: [...inputs, ...(afterBuild ? ordered : [])],
                        ...configured,
                        ...(released && configurations !== undefined && { configurations }),
                        metadata: { description: describe(stacks) },
                    } satisfies TargetConfiguration,
                };
            });
        const definitions = {
            ...Record.fromIterableWith(
                [...programs.values()].filter(({ file }) => requested.has(file)),
                (program) => {
                    const build = targetName('build');
                    const builds = [...(program.closure.needsSelfBuild ? [build] : []), ...(program.closure.needsDepBuild ? [`^${targetGlob('build')}`] : [])];
                    return [
                        program.file,
                        {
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
                                        ...(Record.isEmptyRecord(program.packages)
                                            ? []
                                            : [
                                                  {
                                                      verb: 'codegen',
                                                      target: {
                                                          executor: context.executor('codegen'),
                                                          options: { packages: program.packages },
                                                          cache: true,
                                                          inputs: [{ json: posix.join('{projectRoot}', PulumiProject.file), fields: ['packages'] }, { runtime: 'pulumi version' }, { externalDependencies: ['@pulumi/pulumi', '@types/node', ...program.compilers.map(Struct.get('name'))] }],
                                                          outputs: [posix.join('{projectRoot}', PulumiProject.sdks)],
                                                          metadata: { description: `Generates and compiles a Node SDK per ${PulumiProject.file} packages row into ${PulumiProject.sdks}/<name>/${PulumiProject.language}` },
                                                      } satisfies TargetConfiguration,
                                                  },
                                              ]),
                                        ...(Record.isEmptyRecord(program.packages) && Record.isEmptyRecord(program.assets)
                                            ? []
                                            : [
                                                  {
                                                      verb: 'upgrade',
                                                      tool: 'pulumi',
                                                      target: {
                                                          executor: context.executor('upgrade'),
                                                          parallelism: false,
                                                          inputs: [
                                                              { json: posix.join('{projectRoot}', PulumiProject.file), fields: ['packages'] },
                                                              { json: '{projectRoot}/package.json', fields: ['nx.metadata.pulumi.assets'] },
                                                          ],
                                                          metadata: {
                                                              description: `Upgrades Pulumi package and Terraform provider versions in ${PulumiProject.file}, and GitHub release asset digests in package.json`,
                                                              help: { command: `${context.exec()} nx run --help`, example: { options: { dryRun: true } } },
                                                          },
                                                      } satisfies TargetConfiguration,
                                                  },
                                              ]),
                                        ...runs(program, {
                                            root: program.root,
                                            stacks: `the ${program.projectName} Pulumi stacks`,
                                            inputs: [input(program.root), ...program.config.inputs],
                                            codegen: targetName('codegen'),
                                            before: builds,
                                            after: (verb) => [`^${targetName(verb)}`],
                                            ordered: [],
                                        }),
                                    ],
                                },
                            },
                            sources: Array.dedupe([program.file, program.project, program.entry, ...program.closure.loaded, ...program.config.tsconfigs].map(escapeGlob)),
                            installed: program.installed,
                        },
                    ];
                },
            ),
            ...Record.fromIterableWith(hosted, ({ file, root, configFile, program, buildName, tsEmit, closure, config, installed }) => {
                const projects = [program.projectName];
                const programInput = input(program.root);
                return [
                    file,
                    {
                        projects: {
                            [root]: {
                                targets: runs(program, {
                                    root,
                                    stacks: `the ${readProjectName(root)} hosting stack of ${program.projectName}`,
                                    configurations: { release: { args: '--production' } },
                                    inputs: NxWorkspace.joinInputs([input(root), ...config.inputs, { input: programInput, projects }, { input: programInput, projects, dependencies: true }, ...program.config.inputs.filter((item) => item !== `^${programInput}`)]),
                                    codegen: { projects, target: targetName('codegen') },
                                    before: [],
                                    after: (verb) => [buildName, `^${targetName(verb)}`, ...(verb === 'install' ? [{ projects, target: targetName(verb) }] : [])],
                                    ordered: [{ dependentTasksOutputFiles: '**/*' }],
                                }),
                            },
                        },
                        sources: [
                            ...Array.dedupe([file, configFile, ...closure.loaded, ...config.tsconfigs, ...tsEmit.sources, program.file, program.project, posix.join(program.root, 'project.json'), program.entry, ...program.closure.loaded, ...program.config.tsconfigs]).map(escapeGlob),
                            posix.join(escapeGlob(root), 'vite.config.{js,mjs,ts,cjs,mts,cts}'),
                        ],
                        installed: Array.dedupe([...installed, ...tsEmit.installed, ...program.installed]),
                    },
                ];
            }),
        };
        const configNames = Array.dedupe(hosting.map(({ hosts }) => hosts.config));
        return (file: string) => {
            const root = posix.dirname(file);
            return (
                definitions[file] ??
                (isProject(root) ? { sources: Array.dedupe([file, posix.join(root, 'project.json'), ...configNames.map((name) => posix.join(root, name)), ...programCandidates.map(Struct.get('file'))].map(escapeGlob)), listings: ['**/package.json', `**/${PulumiProject.file}`] } : context.unregistered(root))
            );
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
