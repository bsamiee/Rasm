import { existsSync } from 'node:fs';
import { join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { evaluate } from '@rasm/nx/worker/evaluate';
import { Dependencies } from '@rasm/nx/workspace/dependencies';
import { paths } from '@rasm/nx/workspace/paths';
import { readTsconfigEmit } from '@rasm/nx/workspace/tsconfig';
import { Array, Cause, Effect, FileSystem, Option, Order, Predicate, Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST_GLOB = '**/package.json';
const VITE_CONFIG_FILES = ['vite.config.ts', 'vite.config.mts', 'vite.config.cts', 'vite.config.js', 'vite.config.mjs', 'vite.config.cjs'] as const;
const RUN_CONFIGURATIONS = { release: { args: '--production' }, converged: { args: '--expect-no-changes' } };
const RUNS = {
    install: { args: ['install'], serial: true },
    deploy: { args: ['deploy'], serial: true, configurations: RUN_CONFIGURATIONS },
    'dry-run': { args: ['deploy', '--operation=preview'], serial: false, configurations: RUN_CONFIGURATIONS },
};

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct({})) {}

const Commands = Schema.Struct({ name: Schema.String, bin: Schema.optionalKey(Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.String)])) });

const PackageManifest = Schema.fromJsonString(
    Schema.Struct({
        ...Struct.pick(Commands.fields, ['bin']),
        name: Schema.optionalKey(Schema.String),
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

const ClosureReply = Schema.Struct({ needsSelfBuild: Schema.Boolean, needsDepBuild: Schema.Boolean, packages: Schema.Array(Schema.String) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: MANIFEST_GLOB,
    technology: 'pulumi',
    options: Options,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, configFiles, isProject, input, targetName, targetGlob, readJson, readProjectName, readDeclaredTargets, joinInputs, glob } = context;
        const manifests = yield* Effect.forEach(
            configFiles
                .toSorted(Order.String)
                .map((file) => ({ file, root: posix.dirname(file) }))
                .filter(({ root }) => isProject(root)),
            ({ file, root }) =>
                FileSystem.FileSystem.pipe(
                    Effect.flatMap((fs) => fs.readFileString(join(workspaceRoot, file))),
                    Effect.flatMap(Schema.decodeEffect(PackageManifest)),
                    Effect.mapBoth({ onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not decode`), onSuccess: (manifest) => ({ ...manifest, file, root }) }),
                ),
            { concurrency: 'unbounded' },
        );
        const workspacePackages = Record.fromEntries(manifests.flatMap(({ name, root }) => Array.fromNullishOr(name).map((held) => [held, join(workspaceRoot, root)] as const)));
        const jsonCache: NonNullable<Parameters<typeof readTsconfigEmit>[2]> = new Map();
        const inspect = Effect.fnUntraced(function* (root: string, entry: string, { seeds = [], ...task }: { readonly seeds?: readonly string[]; readonly sdksRoot?: string } = {}) {
            const closure = yield* evaluate({ worker: import.meta.resolve('#/worker'), reply: ClosureReply, source: { workspaceRoot, file: entry }, task: { ...task, projectRoot: join(workspaceRoot, root), workspacePackages } });
            const found = evaluate.findPackages({ workspaceRoot, file: entry, specifiers: seeds, loaded: closure.loaded });
            const config = yield* evaluate.configInputs({ workspaceRoot, root, input: input(root), loaded: closure.loaded, packages: Array.dedupe([...closure.packages, ...found.packages]), jsonCache });
            return { closure, config, installed: found.installed };
        });
        const programCandidates = manifests.flatMap(({ bin, nx, ...manifest }) => {
            const commands = Predicate.isString(bin) ? [bin] : Record.values(bin ?? {});
            return Dependencies.names(manifest, ['dependencies', 'devDependencies']).includes('@pulumi/pulumi') && Predicate.isTupleOf(commands, 1)
                ? [
                      {
                          ...manifest,
                          ...nx.metadata.pulumi,
                          entry: posix.join(manifest.root, commands[0]),
                          projectName: readProjectName(manifest.root),
                          hasCodegen: !Record.isEmptyRecord(nx.metadata.pulumi.packages) || targetName('codegen') in readDeclaredTargets(manifest.root),
                      },
                  ]
                : [];
        });
        const hosting = programCandidates.flatMap((program) => Array.fromNullishOr(program.hosts).map((hosts) => ({ program, hosts })));
        const matched = yield* glob(hosting.map(({ hosts }) => `**/${escapeGlob(hosts.config)}`)).pipe(
            Effect.when(Effect.succeed(Array.isReadonlyArrayNonEmpty(hosting))),
            Effect.map((globbed) => new Set(Option.getOrElse(globbed, Array.empty).flat())),
        );
        const hostedCandidates = manifests
            .filter(({ file }) => missed.includes(file) && !programCandidates.some((program) => program.file === file))
            .flatMap(({ file, root }) =>
                Array.fromNullishOr(hosting.find(({ hosts }) => matched.has(posix.join(root, hosts.config)))).map(({ program, hosts }) => {
                    const tsEmit = readTsconfigEmit(workspaceRoot, root, jsonCache);
                    const hasVite = VITE_CONFIG_FILES.some((name) => existsSync(join(workspaceRoot, root, name)));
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
                    const compilers = Array.findFirst(paths.ancestorsOrSelf(root), (folder) => {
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
                    }).pipe(Option.getOrElse(Array.empty));
                    const inspected = yield* inspect(root, entry, { seeds: ['@pulumi/pulumi'], sdksRoot: join(workspaceRoot, root, 'sdks') });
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
            (host) =>
                Option.match(Option.fromUndefinedOr(programs.get(host.program.file)), {
                    onNone: () => Effect.die(`missing program for ${host.program.file}`),
                    onSome: (program) => Effect.map(inspect(host.root, host.configFile), (inspected) => ({ ...host, ...inspected, program })),
                }),
            { concurrency: 'unbounded' },
        );
        const runs = (
            program: NonNullable<ReturnType<(typeof programs)['get']>>,
            {
                root,
                inputs,
                before,
                after,
                ordered,
            }: { readonly root: string; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly before: NonNullable<TargetConfiguration['dependsOn']>; readonly after: (name: string) => NonNullable<TargetConfiguration['dependsOn']>; readonly ordered: NonNullable<TargetConfiguration['inputs']> },
        ) =>
            Record.collect(RUNS, (verb, { args, serial, ...configured }) => {
                const dependsOn = [...before, ...(serial ? after(targetName(verb)) : [])];
                return {
                    verb,
                    target: {
                        executor: 'nx:run-commands',
                        options: { command: ['node', posix.relative(root, program.entry), ...args], cwd: root },
                        ...(dependsOn.length > 0 && { dependsOn }),
                        ...(serial && { parallelism: false }),
                        inputs: [...inputs, ...(serial ? ordered : [])],
                        ...configured,
                        metadata: { description: `Runs Pulumi program ${program.name ?? program.root}` },
                    } satisfies TargetConfiguration,
                };
            });
        const definitions = {
            ...Record.fromIterableWith(
                [...programs.values()].filter(({ file }) => missed.includes(file)),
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
                                                          inputs: [{ json: '{projectRoot}/package.json', fields: ['nx.metadata.pulumi.packages', 'nx.metadata.pulumi.assets'] }],
                                                          metadata: {
                                                              description: 'Upgrades Pulumi package versions, Terraform provider versions, and GitHub release asset digests in package.json',
                                                              help: { command: `${context.exec()} nx run --help`, example: { options: { dryRun: true } } },
                                                          },
                                                      } satisfies TargetConfiguration,
                                                  },
                                              ]),
                                        ...runs(program, { root: program.root, inputs: [input(program.root), ...program.config.inputs], before: program.hasCodegen ? [targetName('codegen')] : [], after: (name) => [...builds, `^${name}`], ordered: [] }),
                                    ],
                                },
                            },
                            sources: Array.dedupe([program.file, program.entry, ...program.closure.loaded, ...program.config.tsconfigs].map(escapeGlob)),
                            installed: program.installed,
                        },
                    ];
                },
            ),
            ...Record.fromIterableWith(hosted, ({ file, root, configFile, program, buildName, tsEmit, closure, config, installed }) => {
                const [projects, programInput] = [[program.projectName], input(program.root)];
                return [
                    file,
                    {
                        projects: {
                            [root]: {
                                targets: runs(program, {
                                    root,
                                    inputs: joinInputs([input(root), ...config.inputs, { input: programInput, projects }, { input: programInput, projects, dependencies: true }, ...program.config.inputs.filter((item) => item !== `^${programInput}`)]),
                                    before: program.hasCodegen ? [{ projects, target: targetName('codegen') }] : [],
                                    after: (name) => [buildName, `^${name}`, { projects, target: name }],
                                    ordered: [{ dependentTasksOutputFiles: '**/*' }],
                                }),
                            },
                        },
                        sources: [
                            ...Array.dedupe([file, configFile, ...closure.loaded, ...config.tsconfigs, ...tsEmit.sources, program.file, posix.join(program.root, 'project.json'), program.entry, ...program.closure.loaded, ...program.config.tsconfigs]).map(escapeGlob),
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
            return definitions[file] ?? (isProject(root) ? { sources: Array.dedupe([file, posix.join(root, 'project.json'), ...configNames.map((name) => posix.join(root, name)), ...programCandidates.map(Struct.get('file'))].map(escapeGlob)), listings: [MANIFEST_GLOB] } : context.unregistered(root));
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
