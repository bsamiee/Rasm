import { existsSync, realpathSync } from 'node:fs';
import { join, posix, relative } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace, WorkspaceDependencies } from '@rasm/nx/workspace';
import { Array, Effect, Option, Order, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { PulumiProject } from '#/project';

// --- [VALUES] --------------------------------------------------------------------------

const RUNS = {
    install: { args: ['install'], afterBuild: true, describe: (stacks: string) => `Applies ${stacks} on the local machine` },
    deploy: { args: ['deploy'], afterBuild: true, parallelism: false, describe: (stacks: string) => `Applies ${stacks} in the cloud` },
    'dry-run': { args: ['deploy', '--operation=preview'], afterBuild: false, describe: (stacks: string) => `Refreshes provider state and previews ${stacks} in the cloud` },
};
const PACKAGES_INPUT = { json: posix.join('{projectRoot}', PulumiProject.file), fields: ['packages'] };

// --- [TYPES] ---------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(PulumiProject.Package.mapFields((fields) => ({ ...fields, bin: Schema.optionalKey(Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.String)])), name: Schema.optionalKey(Schema.String), ...WorkspaceDependencies.fields })));
const decodeLink = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['link:', Schema.String]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const real = (at: string) => UndefinedOr.liftThrowable((path: string) => realpathSync(path))(at) ?? at;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${PulumiProject.file}`,
    technology: 'pulumi',
    options: Schema.Struct({}),
    nodes: (_missed, context) => {
        const { workspaceRoot, isProject, input, targetName, readProjectName, glob, unregistered } = context;
        const jsonCache: NonNullable<Parameters<typeof Plugin.readTsconfigEmit>[2]> = new Map();
        const build = targetName('build');
        const codegen = targetName('codegen');
        const runs = (spec: {
            readonly root: string;
            readonly entry: string;
            readonly stacks: string;
            readonly flags: readonly string[];
            readonly inputs: NonNullable<TargetConfiguration['inputs']>;
            readonly before: NonNullable<TargetConfiguration['dependsOn']>;
            readonly after: (verb: keyof typeof RUNS) => NonNullable<TargetConfiguration['dependsOn']>;
            readonly ordered: NonNullable<TargetConfiguration['inputs']>;
        }) =>
            Record.collect(RUNS, (verb, { args, afterBuild, describe, ...configured }) => ({
                verb,
                target: {
                    executor: 'nx:run-commands',
                    options: { command: ['node', posix.relative(spec.root, spec.entry), ...args, ...spec.flags], cwd: spec.root },
                    cache: false,
                    dependsOn: [...spec.before, ...(afterBuild ? spec.after(verb) : [])],
                    inputs: [...spec.inputs, ...(afterBuild ? spec.ordered : [])],
                    ...configured,
                    metadata: { description: describe(spec.stacks) },
                } satisfies TargetConfiguration,
            }));
        const inspect = (root: string, entry: string, { seeds = [], sdksRoot, generated = [] }: { readonly seeds?: readonly string[]; readonly sdksRoot?: string; readonly generated?: readonly string[] } = {}) => {
            const realSdks = UndefinedOr.map(sdksRoot, real);
            const inSdks = (at: string) => realSdks !== undefined && NxWorkspace.isContained(relative(realSdks, at));
            const traced = existsSync(join(workspaceRoot, entry))
                ? Plugin.imports({
                      workspaceRoot,
                      file: entry,
                      specifiers: seeds,
                      follow: (at) => {
                          const resolved = real(at);
                          return !inSdks(at) && !inSdks(resolved) && (NxWorkspace.isWorkspacePath(NxWorkspace.relativize(workspaceRoot, at)) || NxWorkspace.isWorkspacePath(NxWorkspace.relativize(workspaceRoot, resolved)));
                      },
                      ...(generated.length > 0 && { generated: { root: join(workspaceRoot, root), names: generated } }),
                  })
                : undefined;
            const [fallbacks, concrete] = Array.partition(
                (traced?.files ?? []).map((at) => NxWorkspace.relativize(workspaceRoot, at)),
                (rel) => (rel.endsWith('/**/*') ? Result.succeed(NxWorkspace.normalizeRoot(rel.slice(0, -5))) : Result.fail(rel)),
            );
            const loaded = Array.dedupe(concrete.filter(NxWorkspace.isWorkspacePath));
            const config = Plugin.configInputs({ workspaceRoot, root, input: input(root), loaded, packages: traced?.packages ?? [], jsonCache });
            return { needsSelfBuild: traced === undefined || fallbacks.includes(root), needsDepBuild: fallbacks.some((dir) => dir !== root), loaded, config, installed: traced?.installed ?? [] };
        };
        const buildNode = Effect.fnUntraced(function* (file: string, root: string) {
            const manifestFile = posix.join(root, 'package.json');
            const [manifest, { packages }] = yield* Effect.all([NxWorkspace.decodeOptionalFile(Manifest, manifestFile, { root: workspaceRoot }), NxWorkspace.decodeFile(PulumiProject.Document, file, { root: workspaceRoot })], { concurrency: 'unbounded' });
            const entryOf = manifest.pipe(
                Option.flatMap((stated) => {
                    const commands = Predicate.isString(stated.bin) ? [stated.bin] : Record.values(stated.bin ?? {});
                    return Predicate.isTupleOf(commands, 1) ? Option.some({ stated, entry: posix.join(root, commands[0]) }) : Option.none();
                }),
            );
            return yield* Option.match(entryOf, {
                onNone: () => Effect.succeed({ sources: [file, manifestFile].map(escapeGlob) }),
                onSome: Effect.fnUntraced(function* ({ stated: { nx, ...pkg }, entry }) {
                    const { appConfig, assets, builds } = nx.metadata.pulumi;
                    const projectName = readProjectName(root);
                    const compiler = Array.findFirst(['@typescript/native', 'typescript'] as const, (name) => Option.map(Option.fromUndefinedOr(NxWorkspace.findManifest(name, join(workspaceRoot, manifestFile))), (installed) => ({ name, installed })));
                    const sdkPaths = new Set(Record.keys(packages).map((name) => posix.join(PulumiProject.sdks, name, PulumiProject.language)));
                    const generated = Array.dedupe(Struct.keys(WorkspaceDependencies.fields).flatMap((section) => Record.keys(Record.filter(pkg[section], (range) => Option.exists(decodeLink(range), ([, path]) => sdkPaths.has(NxWorkspace.normalizeRoot(path)))))));
                    const inspected = inspect(root, entry, { seeds: ['@pulumi/pulumi'], sdksRoot: join(workspaceRoot, root, PulumiProject.sdks), generated });
                    const hosted = (appConfig === undefined ? Array.empty<string>() : (yield* glob([`**/${escapeGlob(appConfig)}`])).flat().toSorted(Order.String))
                        .map((configFile) => ({ configFile, root: NxWorkspace.normalizeRoot(posix.dirname(configFile)) }))
                        .filter(({ root: hostRoot }) => hostRoot !== root && isProject(hostRoot))
                        .map((host) => ({ ...host, file: posix.join(host.root, 'package.json'), ...inspect(host.root, host.configFile) }));
                    const programInput = input(root);
                    const hasPackages = !Record.isEmptyRecord(packages);
                    const programFiles = [manifestFile, file, ...inspected.loaded].map((at) => NxWorkspace.fileset(at));
                    const programProject: Plugin['ProjectDefinition'] = {
                        clean: { cacheCommands: [['pulumi', 'plugin', 'rm', '--all', '--yes'] as const], metadata: { description: 'Under configuration cache, removes every plugin the Pulumi CLI downloaded, keeping local stacks, backups, and history', help: Plugin.help('pulumi plugin rm --help') } },
                        targets: [
                            ...(hasPackages
                                ? [
                                      {
                                          verb: 'codegen',
                                          target: {
                                              executor: context.executor('codegen'),
                                              weight: context.cores,
                                              options: { packages },
                                              cache: true,
                                              inputs: [PACKAGES_INPUT, { runtime: 'pulumi version' }, { externalDependencies: ['@pulumi/pulumi', '@types/node', ...compiler.pipe(Option.map(Struct.get('name')), Option.toArray)] }],
                                              outputs: [posix.join('{projectRoot}', PulumiProject.sdks)],
                                              metadata: { description: `Generates and compiles a Node SDK per ${PulumiProject.file} packages row into ${PulumiProject.sdks}/<name>/${PulumiProject.language}` },
                                          } satisfies TargetConfiguration,
                                      },
                                      ...['check', 'fix', ...(inspected.needsSelfBuild ? ['build'] : [])].map((verb) => ({ verb, technology: null, target: { dependsOn: ['...', codegen] } })),
                                  ]
                                : []),
                            ...(hasPackages || !Record.isEmptyRecord(assets)
                                ? [
                                      context.upgrade({
                                          options: { commands: [{ executor: context.executor('upgrade'), options: {} }] },
                                          parallelism: false,
                                          inputs: [PACKAGES_INPUT, { json: '{projectRoot}/package.json', fields: ['nx.metadata.pulumi.assets'] }],
                                          description: `Upgrades Pulumi package and Terraform provider versions in ${PulumiProject.file}, and GitHub release asset digests in package.json`,
                                          help: `${context.exec()} nx run --help`,
                                      }),
                                  ]
                                : []),
                            ...runs({
                                root,
                                entry,
                                stacks: `the ${projectName} Pulumi stacks`,
                                flags: hosted.map(({ configFile }) => `--hosting=${posix.relative(root, configFile)}`),
                                inputs: Plugin.joinInputs([
                                    ...programFiles,
                                    ...inspected.config.inputs,
                                    ...hosted.flatMap((host) => [...[host.file, host.configFile, ...host.loaded, ...host.config.tsconfigs].map((at) => NxWorkspace.fileset(at)), ...host.config.inputs.filter((item) => typeof item !== 'string' || !item.includes('{projectRoot}'))]),
                                ]),
                                before: [...(hasPackages ? [codegen] : []), ...(inspected.needsSelfBuild ? [build] : []), ...(inspected.needsDepBuild ? [`^${build}`] : [])],
                                after: (verb) => [`^${targetName(verb)}`],
                                ordered: [],
                            }),
                        ],
                    };
                    const hostedProjects = Record.fromIterableWith(hosted, (host): readonly [string, Plugin['ProjectDefinition']] => [
                        host.root,
                        {
                            targets: runs({
                                root: host.root,
                                entry,
                                stacks: `the ${readProjectName(host.root)} hosting stack of ${projectName}`,
                                flags: [`--app-config=${appConfig}`],
                                inputs: Plugin.joinInputs([
                                    ...[host.file, host.configFile, ...host.loaded].map((at) => NxWorkspace.fileset(at)),
                                    ...host.config.inputs,
                                    ...programFiles,
                                    { input: programInput, projects: [projectName], dependencies: true },
                                    ...inspected.config.inputs.filter((item) => item !== `^${programInput}`),
                                ]),
                                before: hasPackages ? [{ projects: [projectName], target: codegen }] : [],
                                after: (verb) => [builds[verb] ?? build, `^${targetName(verb)}`, ...(verb === 'install' ? [{ projects: [projectName], target: targetName(verb) }] : [])],
                                ordered: [{ dependentTasksOutputFiles: '**/*', transitive: true }],
                            }),
                        },
                    ]);
                    return {
                        projects: { [root]: programProject, ...hostedProjects },
                        sources: Array.dedupe([file, manifestFile, posix.join(root, 'project.json'), entry, ...inspected.loaded, ...inspected.config.tsconfigs, ...hosted.flatMap((host) => [host.file, host.configFile, ...host.loaded, ...host.config.tsconfigs])].map(escapeGlob)),
                        listings: appConfig === undefined ? [] : [`**/${escapeGlob(appConfig)}`],
                        installed: Array.dedupe([...inspected.installed, ...compiler.pipe(Option.map(Struct.get('installed')), Option.toArray), ...hosted.flatMap(Struct.get('installed'))]),
                    };
                }),
            });
        });
        return (file: string) => {
            const root = NxWorkspace.normalizeRoot(posix.dirname(file));
            return isProject(root) ? buildNode(file, root) : unregistered(root, [escapeGlob(file)]);
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
