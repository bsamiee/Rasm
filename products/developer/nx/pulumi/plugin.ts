import { join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Filter, Option, Order, Record, Schema, Struct, UndefinedOr } from 'effect';
import { PulumiProject } from '#/project';

// --- [VALUES] --------------------------------------------------------------------------

const RUNS = {
    install: { options: { scope: 'local' }, applies: true, describe: (stacks: string) => `Applies ${stacks} on the local machine` },
    deploy: { options: { scope: 'cloud' }, applies: true, parallelism: false, describe: (stacks: string) => `Applies ${stacks} in the cloud` },
    'dry-run': { options: { scope: 'cloud', dryRun: true }, applies: false, describe: (stacks: string) => `Refreshes provider state and previews ${stacks} in the cloud` },
};
const PACKAGES_INPUT = { json: posix.join('{projectRoot}', PulumiProject.file), fields: ['packages'] };

// --- [TYPES] ---------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(PulumiProject.Package.mapFields(Struct.assign({ main: Schema.optionalKey(Schema.NonEmptyString) })));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${PulumiProject.file}`,
    technology: 'pulumi',
    options: Schema.Struct({}),
    nodes: (_missed, context) => {
        const { workspaceRoot, isProject, input, targetName, readProjectName, glob } = context;
        const build = targetName('build');
        const codegen = targetName('codegen');
        const runs = (spec: { readonly options: object; readonly stacks: string; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly before: NonNullable<TargetConfiguration['dependsOn']>; readonly after: (verb: keyof typeof RUNS) => NonNullable<TargetConfiguration['dependsOn']> }) =>
            Record.collect(RUNS, (verb, { options, applies, describe, ...configured }) => ({
                verb,
                target: { executor: context.executor('stack'), options: { ...spec.options, ...options }, cache: false, dependsOn: [...spec.before, ...(applies ? spec.after(verb) : [])], inputs: spec.inputs, ...configured, metadata: { description: describe(spec.stacks) } } satisfies TargetConfiguration,
            }));
        const buildNode = Effect.fnUntraced(function* (file: string, root: string) {
            const manifestFile = posix.join(root, 'package.json');
            const [manifest, { packages }] = yield* Effect.all([NxWorkspace.decodeOptionalFile(Manifest, manifestFile, { root: workspaceRoot }), NxWorkspace.decodeFile(PulumiProject.Document, file, { root: workspaceRoot })], { concurrency: 'unbounded' });
            return yield* Option.match(
                Option.flatMapNullishOr(manifest, ({ main, nx }) => UndefinedOr.map(main, (stated) => ({ main: stated, ...nx.metadata.pulumi }))),
                {
                    onNone: () => Effect.succeed<Plugin['NodeResult']>({}),
                    onSome: Effect.fnUntraced(function* ({ main, appConfig, assets }) {
                        const projectName = readProjectName(root);
                        const programInput = input(root);
                        const hasPackages = !Record.isEmptyRecord(packages);
                        const sdks = posix.join(root, PulumiProject.sdks);
                        const inspect = Effect.fnUntraced(function* (home: string, entry: string) {
                            const {
                                files,
                                packages: external,
                                installed,
                            } = Plugin.imports({
                                workspaceRoot,
                                file: entry,
                                follow: (at) => {
                                    const path = NxWorkspace.relativize(workspaceRoot, at);
                                    return NxWorkspace.isWorkspacePath(path) && !NxWorkspace.isContained(posix.relative(sdks, path));
                                },
                            });
                            const reached = files.map((at) => NxWorkspace.relativize(workspaceRoot, at));
                            const loaded = (yield* glob(reached.map(escapeGlob))).flat();
                            return {
                                root: home,
                                entry,
                                loaded,
                                installed,
                                builders: Array.difference(reached, loaded).flatMap((at) => Array.fromNullishOr(NxWorkspace.ancestors(at).find(isProject))),
                                inputs: [...[posix.join(home, 'package.json'), ...loaded].map((at) => NxWorkspace.fileset(at)), { externalDependencies: [...external] }],
                            };
                        });
                        const buildsOf = (inspections: readonly { readonly builders: readonly string[] }[]) => Array.match(Array.dedupe(inspections.flatMap(Struct.get('builders'))), { onEmpty: () => [], onNonEmpty: (owners) => [{ projects: owners.map((owner) => readProjectName(owner)), target: build }] });
                        const listings = Array.fromNullishOr(appConfig).map((name) => `**/${escapeGlob(name)}`);
                        const [configs, unowned] = Array.partition(
                            (yield* glob(listings))
                                .flat()
                                .toSorted(Order.String)
                                .filter((at) => posix.dirname(at) !== root),
                            Filter.fromPredicate((at) => isProject(posix.dirname(at))),
                        );
                        const program = yield* inspect(root, posix.join(root, main));
                        const hosted = yield* Effect.forEach(configs, (at) => inspect(posix.dirname(at), at));
                        const compilers = hasPackages
                            ? Array.take(
                                  ['@typescript/native', 'typescript'].flatMap((name) => Array.fromNullishOr(NxWorkspace.findManifest(name, join(workspaceRoot, manifestFile))).map((installed) => ({ name, installed }))),
                                  1,
                              )
                            : [];
                        const programInputs = [NxWorkspace.fileset(file), ...program.inputs];
                        const programProject: Plugin['ProjectDefinition'] = {
                            targets: [
                                ...(hasPackages
                                    ? [
                                          (yield* context.codegen({ root, module: `${context.pluginName}/sdks`, options: { packages }, inputs: [PACKAGES_INPUT, { runtime: 'pulumi version' }, { externalDependencies: ['@pulumi/pulumi', '@types/node', ...compilers.map(Struct.get('name'))] }] })).row,
                                          ...(program.builders.includes(root) ? [{ verb: 'build', technology: null, target: { dependsOn: ['...', codegen] } }] : []),
                                      ]
                                    : []),
                                ...(hasPackages || !Record.isEmptyRecord(assets)
                                    ? [
                                          context.upgrade({
                                              options: { commands: [{ executor: context.executor('upgrade'), options: {} }] },
                                              parallelism: false,
                                              inputs: [PACKAGES_INPUT, { json: '{projectRoot}/package.json', fields: ['nx.metadata.pulumi.assets'] }],
                                              description: `Upgrades Pulumi package and Terraform provider versions in ${PulumiProject.file}, and GitHub release asset digests in package.json`,
                                          }),
                                      ]
                                    : []),
                                ...runs({
                                    options: { cwd: root, hosted: hosted.map(Struct.get('entry')) },
                                    stacks: `the ${projectName} Pulumi stacks`,
                                    inputs: [...programInputs, `^${programInput}`, ...hosted.flatMap(Struct.get('inputs'))],
                                    before: [...(hasPackages ? [codegen] : []), ...buildsOf([program, ...hosted])],
                                    after: (verb) => [`^${targetName(verb)}`],
                                }),
                            ],
                        };
                        const hostedProjects = Record.fromIterableWith(hosted, (host): readonly [string, Plugin['ProjectDefinition']] => [
                            host.root,
                            {
                                targets: runs({
                                    options: { cwd: root, app: { config: host.entry, build } },
                                    stacks: `the ${readProjectName(host.root)} hosting stack of ${projectName}`,
                                    inputs: [...host.inputs, `^${input(host.root)}`, ...programInputs, { input: programInput, projects: [projectName], dependencies: true }, { dependentTasksOutputFiles: '**/*', transitive: true }],
                                    before: [...(hasPackages ? [{ projects: [projectName], target: codegen }] : []), build, ...buildsOf([program, host])],
                                    after: (verb) => [`^${targetName(verb)}`, ...(verb === 'install' ? [{ projects: [projectName], target: targetName(verb) }] : [])],
                                }),
                            },
                        ]);
                        return {
                            projects: { [root]: programProject, ...hostedProjects },
                            sources: [
                                program.entry,
                                ...[program, ...hosted].flatMap(Struct.get('loaded')),
                                ...Array.cartesianWith(
                                    unowned.map((at) => posix.dirname(at)),
                                    ['package.json', 'project.json'],
                                    posix.join,
                                ),
                                ...(unowned.length > 0 ? NxWorkspace.MANIFESTS : []),
                            ].map(escapeGlob),
                            listings: [...listings, ...[program, ...hosted].flatMap(Struct.get('builders')).map((at) => posix.join(escapeGlob(at), '**/*'))],
                            installed: [...compilers, program, ...hosted].flatMap(({ installed }) => installed),
                        };
                    }),
                },
            );
        });
        return (file: string) => {
            const root = posix.dirname(file);
            return isProject(root) ? buildNode(file, root) : {};
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
