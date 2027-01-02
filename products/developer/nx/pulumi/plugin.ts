import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Filter, Option, Order, Record, Schema, Struct, UndefinedOr } from 'effect';
import type { stackExecutor } from '#/executors/stack/executor';
import { PulumiProject } from '#/project';

// --- [VALUES] --------------------------------------------------------------------------

const BUILT_INPUT = { dependentTasksOutputFiles: '**/*', transitive: true };
const PACKAGES_INPUT = { json: posix.join('{projectRoot}', PulumiProject.file), fields: ['packages'] };

const RUNS = {
    install: { options: { scope: 'local' }, describe: (stacks: string) => `Applies ${stacks} on the local machine` },
    deploy: { options: { scope: 'cloud' }, parallelism: false, describe: (stacks: string) => `Applies ${stacks} in the cloud` },
    'dry-run': { options: { scope: 'cloud', dryRun: true }, describe: (stacks: string) => `Refreshes provider state and previews ${stacks} in the cloud` },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(PulumiProject.PackageJson.mapFields(Struct.assign({ main: Schema.optionalKey(Schema.NonEmptyString) })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${PulumiProject.file}`,
    technology: 'pulumi',
    options: Schema.Struct({}),
    nodes: (_missed, context) => {
        const { workspaceRoot, isProject, targetName, readProjectName, glob } = context;
        const build = targetName('build');
        const codegen = targetName('codegen');
        const buildNode = Effect.fnUntraced(function* (file: string, root: string) {
            const manifestFile = posix.join(root, 'package.json');
            const [manifest, { packages }] = yield* Effect.all([NxWorkspace.decodeOptionalFile(Manifest, manifestFile, { root: workspaceRoot }), NxWorkspace.decodeFile(PulumiProject.Json, file, { root: workspaceRoot })], { concurrency: 'unbounded' });
            return yield* Option.match(
                Option.flatMapNullishOr(manifest, ({ main, nx }) => UndefinedOr.map(main, (entryModule) => ({ main: entryModule, ...nx.metadata.pulumi }))),
                {
                    onNone: () => Effect.succeed<Plugin['NodeResult']>({}),
                    onSome: Effect.fnUntraced(function* ({ main, appConfig, assets }) {
                        const projectName = readProjectName(root);
                        const hasPackages = !Record.isEmptyRecord(packages);
                        const inspect = Effect.fnUntraced(function* (entry: string) {
                            const { files, packages: external, installed } = Plugin.imports({ workspaceRoot, file: entry, follow: true, exclude: posix.join(root, PulumiProject.sdks) });
                            const importedFiles = files.map((importedFile) => NxWorkspace.relativize(workspaceRoot, importedFile));
                            const trackedFiles = (yield* glob(importedFiles.map(escapeGlob))).flat();
                            return {
                                entry,
                                trackedFiles,
                                installed,
                                builders: Array.difference(importedFiles, trackedFiles).flatMap((importedFile) => Array.fromNullishOr(NxWorkspace.ancestors(importedFile).find(isProject))),
                                inputs: [...trackedFiles.map((trackedFile) => NxWorkspace.fileset(trackedFile)), { externalDependencies: [...external] }],
                            };
                        });
                        const listings = Array.fromNullishOr(appConfig).map((name) => `**/${escapeGlob(name)}`);
                        const [configs, unowned] = Array.partition(
                            (yield* glob(listings))
                                .flat()
                                .toSorted(Order.String)
                                .filter((configFile) => posix.dirname(configFile) !== root),
                            Filter.fromPredicate((configFile) => isProject(posix.dirname(configFile))),
                        );
                        const program = yield* inspect(posix.join(root, main));
                        const hostedInspections = yield* Effect.forEach(configs, inspect);
                        const inspections = [program, ...hostedInspections];
                        const compilers = hasPackages ? Option.toArray(Array.findFirst(['@typescript/native', 'typescript'], (name) => Option.map(Option.fromUndefinedOr(NxWorkspace.findManifest(name, join(workspaceRoot, manifestFile))), (installed) => ({ name, installed })))) : [];
                        const programInputs = [NxWorkspace.fileset(file), ...program.inputs];
                        const programTargets = [
                            ...(hasPackages
                                ? [
                                      (yield* context.codegen({ root, module: `${context.pluginName}/sdks`, options: { packages }, dependsOn: [], inputs: [PACKAGES_INPUT, { runtime: 'pulumi version' }, { externalDependencies: ['@pulumi/pulumi', '@types/node', ...compilers.map(Struct.get('name'))] }] })).row,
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
                        ];
                        const projects = Record.fromIterableWith(inspections, (member): readonly [string, Plugin['ProjectDefinition']] => {
                            const hosted = member !== program;
                            const folder = hosted ? posix.dirname(member.entry) : root;
                            const stacks = hosted ? `the ${readProjectName(folder)} hosting stack of ${projectName}` : `the ${projectName} Pulumi stacks`;
                            const selection = hosted ? { app: { config: member.entry, build } } : { hosted: hostedInspections.map(Struct.get('entry')) };
                            const builders = Array.dedupe((hosted ? [program, member] : inspections).flatMap(Struct.get('builders')));
                            const prerequisites = [...(hasPackages ? [hosted ? { projects: [projectName], target: codegen } : codegen] : []), ...(hosted ? [build] : []), ...(builders.length > 0 ? [{ projects: builders.map((owner) => readProjectName(owner)), target: build }] : [])];
                            const inputs = hosted ? [...member.inputs, ...programInputs, BUILT_INPUT] : [...programInputs, ...hostedInspections.flatMap(Struct.get('inputs')), ...(builders.length > 0 ? [BUILT_INPUT] : [])];
                            const runs = Record.collect(RUNS, (verb, { options, describe, ...configured }): Plugin['TargetRow'] => ({
                                verb,
                                local: options.scope === 'local' ? 'target' : false,
                                target: {
                                    executor: context.executor('stack'),
                                    options: { cwd: root, ...selection, ...options } satisfies (typeof stackExecutor)['options']['Encoded'],
                                    cache: false,
                                    dependsOn: [...prerequisites, ...('dryRun' in options ? [] : [`^${targetName(verb)}`]), ...(hosted && options.scope === 'local' ? [{ projects: [projectName], target: targetName(verb) }] : [])],
                                    inputs,
                                    ...configured,
                                    metadata: { description: describe(stacks) },
                                },
                            }));
                            return [folder, { targets: hosted ? runs : [...programTargets, ...runs] }];
                        });
                        return {
                            projects,
                            folders: unowned.map(posix.dirname),
                            sources: [program.entry, ...inspections.flatMap(Struct.get('trackedFiles'))].map(escapeGlob),
                            listings: [...listings, ...inspections.flatMap(Struct.get('builders')).map((builderRoot) => posix.join(escapeGlob(builderRoot), '**/*'))],
                            installed: [...compilers, ...inspections].flatMap(({ installed }) => installed),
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
