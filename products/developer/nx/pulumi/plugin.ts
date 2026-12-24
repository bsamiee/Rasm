import { existsSync, realpathSync } from 'node:fs';
import { join, posix, relative } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Order, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { PulumiProject } from '#/project';

// --- [VALUES] --------------------------------------------------------------------------

const RUNS = {
    install: { options: { scope: 'local' }, applies: true, describe: (stacks: string) => `Applies ${stacks} on the local machine` },
    deploy: { options: { scope: 'cloud' }, applies: true, parallelism: false, describe: (stacks: string) => `Applies ${stacks} in the cloud` },
    'dry-run': { options: { scope: 'cloud', dryRun: true }, applies: false, describe: (stacks: string) => `Refreshes provider state and previews ${stacks} in the cloud` },
};
const PACKAGES_INPUT = { json: posix.join('{projectRoot}', PulumiProject.file), fields: ['packages'] };

// --- [TYPES] ---------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(PulumiProject.Package.mapFields((fields) => ({ ...fields, name: Schema.optionalKey(Schema.String), main: Schema.optionalKey(Schema.NonEmptyString), ...NxWorkspace.dependencyFields })));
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
        const jsonCache: NonNullable<Parameters<typeof Plugin.configInputs>[0]['jsonCache']> = new Map();
        const build = targetName('build');
        const codegen = targetName('codegen');
        const runs = (spec: { readonly options: object; readonly stacks: string; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly before: NonNullable<TargetConfiguration['dependsOn']>; readonly after: (verb: keyof typeof RUNS) => NonNullable<TargetConfiguration['dependsOn']> }) =>
            Record.collect(RUNS, (verb, { options, applies, describe, ...configured }) => ({
                verb,
                target: { executor: context.executor('stack'), options: { ...spec.options, ...options }, cache: false, dependsOn: [...spec.before, ...(applies ? spec.after(verb) : [])], inputs: spec.inputs, ...configured, metadata: { description: describe(spec.stacks) } } satisfies TargetConfiguration,
            }));
        const inspect = Effect.fnUntraced(function* (root: string, entry: string, { sdksRoot, generated = [] }: { readonly sdksRoot?: string; readonly generated?: readonly string[] } = {}) {
            const realSdks = UndefinedOr.map(sdksRoot, real);
            const inSdks = (at: string) => realSdks !== undefined && NxWorkspace.isContained(relative(realSdks, at));
            const traced = existsSync(join(workspaceRoot, entry))
                ? Plugin.imports({
                      workspaceRoot,
                      file: entry,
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
            const tracked = new Set((yield* glob(loaded.map(escapeGlob))).flat());
            const builders = Array.dedupe([...(traced === undefined ? [root] : []), ...fallbacks, ...loaded.filter((at) => !tracked.has(at)).flatMap((at) => Array.fromNullishOr(NxWorkspace.ancestors(at).find(isProject)))]);
            const config = Plugin.configInputs({ workspaceRoot, root, input: input(root), loaded, packages: traced?.packages ?? [], jsonCache });
            return { builders, loaded, config, installed: traced?.installed ?? [] };
        });
        const buildsOf = (roots: readonly string[]) => Array.match(Array.dedupe(roots), { onEmpty: () => [], onNonEmpty: (owners) => [{ projects: owners.map((owner) => readProjectName(owner)), target: build }] });
        const buildNode = Effect.fnUntraced(function* (file: string, root: string) {
            const manifestFile = posix.join(root, 'package.json');
            const [manifest, { packages }] = yield* Effect.all([NxWorkspace.decodeOptionalFile(Manifest, manifestFile, { root: workspaceRoot }), NxWorkspace.decodeFile(PulumiProject.Document, file, { root: workspaceRoot })], { concurrency: 'unbounded' });
            return yield* Option.match(
                Option.flatMapNullishOr(manifest, (stated) => UndefinedOr.map(stated.main, (main) => ({ stated, main }))),
                {
                    onNone: () => Effect.succeed({ sources: [file, manifestFile].map(escapeGlob) }),
                    onSome: Effect.fnUntraced(function* ({ stated: { nx, ...pkg }, main }) {
                        const entry = posix.join(root, main);
                        const { appConfig, assets } = nx.metadata.pulumi;
                        const projectName = readProjectName(root);
                        const compiler = Array.findFirst(['@typescript/native', 'typescript'] as const, (name) => Option.map(Option.fromUndefinedOr(NxWorkspace.findManifest(name, join(workspaceRoot, manifestFile))), (installed) => ({ name, installed })));
                        const sdkPaths = new Set(Record.keys(packages).map((name) => posix.join(PulumiProject.sdks, name, PulumiProject.language)));
                        const generated = Array.dedupe(Struct.keys(NxWorkspace.dependencyFields).flatMap((section) => Record.keys(Record.filter(pkg[section], (range) => Option.exists(decodeLink(range), ([, path]) => sdkPaths.has(NxWorkspace.normalizeRoot(path)))))));
                        const inspected = yield* inspect(root, entry, { sdksRoot: join(workspaceRoot, root, PulumiProject.sdks), generated });
                        const needsSelfBuild = inspected.builders.includes(root);
                        const hosted = yield* Effect.forEach(
                            (appConfig === undefined ? Array.empty<string>() : (yield* glob([`**/${escapeGlob(appConfig)}`])).flat().toSorted(Order.String))
                                .map((configFile) => ({ configFile, root: NxWorkspace.normalizeRoot(posix.dirname(configFile)) }))
                                .filter(({ root: hostRoot }) => hostRoot !== root && isProject(hostRoot)),
                            (host) => Effect.map(inspect(host.root, host.configFile), (read) => ({ ...host, file: posix.join(host.root, 'package.json'), ...read })),
                        );
                        const programInput = input(root);
                        const hasPackages = !Record.isEmptyRecord(packages);
                        const generation = hasPackages
                            ? yield* Effect.asSome(
                                  context.codegen({ root, module: `${context.pluginName}/sdks`, options: { packages }, inputs: [PACKAGES_INPUT, { runtime: 'pulumi version' }, { externalDependencies: ['@pulumi/pulumi', '@types/node', ...compiler.pipe(Option.map(Struct.get('name')), Option.toArray)] }] }),
                              )
                            : Option.none();
                        const programFiles = [manifestFile, file, ...inspected.loaded].map((at) => NxWorkspace.fileset(at));
                        const programProject: Plugin['ProjectDefinition'] = {
                            targets: [
                                ...Option.toArray(generation).flatMap(({ row }) => [row, ...(needsSelfBuild ? [{ verb: 'build', technology: null, target: { dependsOn: ['...', codegen] } }] : [])]),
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
                                    options: { cwd: root, hosted: hosted.map(Struct.get('configFile')) },
                                    stacks: `the ${projectName} Pulumi stacks`,
                                    inputs: Plugin.joinInputs([
                                        ...programFiles,
                                        ...inspected.config.inputs,
                                        ...hosted.flatMap((host) => [...[host.file, host.configFile, ...host.loaded, ...host.config.tsconfigs].map((at) => NxWorkspace.fileset(at)), ...host.config.inputs.filter((item) => typeof item !== 'string' || !item.includes('{projectRoot}'))]),
                                    ]),
                                    before: [...(hasPackages ? [codegen] : []), ...(needsSelfBuild ? [build] : []), ...(inspected.builders.some((owner) => owner !== root) ? [`^${build}`] : []), ...buildsOf(hosted.flatMap(Struct.get('builders')))],
                                    after: (verb) => [`^${targetName(verb)}`],
                                }),
                            ],
                        };
                        const hostedProjects = Record.fromIterableWith(hosted, (host): readonly [string, Plugin['ProjectDefinition']] => [
                            host.root,
                            {
                                targets: runs({
                                    options: { cwd: root, app: { config: host.configFile, build } },
                                    stacks: `the ${readProjectName(host.root)} hosting stack of ${projectName}`,
                                    inputs: Plugin.joinInputs([
                                        ...[host.file, host.configFile, ...host.loaded].map((at) => NxWorkspace.fileset(at)),
                                        ...host.config.inputs,
                                        ...programFiles,
                                        { input: programInput, projects: [projectName], dependencies: true },
                                        ...inspected.config.inputs.filter((item) => item !== `^${programInput}`),
                                        { dependentTasksOutputFiles: '**/*', transitive: true },
                                    ]),
                                    before: [...(hasPackages ? [{ projects: [projectName], target: codegen }] : []), build, ...buildsOf([...inspected.builders, ...host.builders])],
                                    after: (verb) => [`^${targetName(verb)}`, ...(verb === 'install' ? [{ projects: [projectName], target: targetName(verb) }] : [])],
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
                },
            );
        });
        return (file: string) => {
            const root = NxWorkspace.normalizeRoot(posix.dirname(file));
            return isProject(root) ? buildNode(file, root) : unregistered(root, [escapeGlob(file)]);
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
