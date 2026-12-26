import { join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Filter, Option, Order, Record, Schema, Struct, UndefinedOr } from 'effect';
import { PulumiProject } from '#/project';

// --- [VALUES] --------------------------------------------------------------------------

const RUNS = {
    install: { options: { scope: 'local' }, applies: true, followsProgram: true, describe: (stacks: string) => `Applies ${stacks} on the local machine` },
    deploy: { options: { scope: 'cloud' }, applies: true, followsProgram: false, parallelism: false, describe: (stacks: string) => `Applies ${stacks} in the cloud` },
    'dry-run': { options: { scope: 'cloud', dryRun: true }, applies: false, followsProgram: false, describe: (stacks: string) => `Refreshes provider state and previews ${stacks} in the cloud` },
};
const BUILT_INPUT = { dependentTasksOutputFiles: '**/*', transitive: true };
const PACKAGES_INPUT = { json: posix.join('{projectRoot}', PulumiProject.file), fields: ['packages'] };

// --- [TYPES] ---------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(PulumiProject.PackageJson.mapFields(Struct.assign({ main: Schema.optionalKey(Schema.NonEmptyString) })));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${PulumiProject.file}`,
    technology: 'pulumi',
    options: Schema.Struct({}),
    nodes: (_missed, context) => {
        const { workspaceRoot, isProject, targetName, readProjectName, glob } = context;
        const build = targetName('build');
        const codegen = targetName('codegen');
        const runs = (spec: { readonly options: object; readonly stacks: string; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly prerequisites: NonNullable<TargetConfiguration['dependsOn']>; readonly program?: string }) =>
            Record.collect(RUNS, (verb, { options, applies, followsProgram, describe, ...configured }) => ({
                verb,
                target: {
                    executor: context.executor('stack'),
                    options: { ...spec.options, ...options },
                    cache: false,
                    dependsOn: [...spec.prerequisites, ...(applies ? [`^${targetName(verb)}`] : []), ...(followsProgram ? Array.fromNullishOr(spec.program).map((program) => ({ projects: [program], target: targetName(verb) })) : [])],
                    inputs: spec.inputs,
                    ...configured,
                    metadata: { description: describe(spec.stacks) },
                } satisfies TargetConfiguration,
            }));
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
                        const buildsOf = (inspections: readonly { readonly builders: readonly string[] }[]) => Array.match(Array.dedupe(inspections.flatMap(Struct.get('builders'))), { onEmpty: () => [], onNonEmpty: (owners) => [{ projects: owners.map((owner) => readProjectName(owner)), target: build }] });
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
                        const compilers = hasPackages
                            ? Array.take(
                                  ['@typescript/native', 'typescript'].flatMap((name) => Array.fromNullishOr(NxWorkspace.findManifest(name, join(workspaceRoot, manifestFile))).map((installed) => ({ name, installed }))),
                                  1,
                              )
                            : [];
                        const programInputs = [NxWorkspace.fileset(file), ...program.inputs];
                        const builds = buildsOf([program, ...hostedInspections]);
                        const programProject: Plugin['ProjectDefinition'] = {
                            targets: [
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
                                ...runs({
                                    options: { cwd: root, hosted: hostedInspections.map(Struct.get('entry')) },
                                    stacks: `the ${projectName} Pulumi stacks`,
                                    inputs: [...programInputs, ...hostedInspections.flatMap(Struct.get('inputs')), ...builds.map(() => BUILT_INPUT)],
                                    prerequisites: [...(hasPackages ? [codegen] : []), ...builds],
                                }),
                            ],
                        };
                        const hostedProjects = Record.fromIterableWith(hostedInspections, (host): readonly [string, Plugin['ProjectDefinition']] => [
                            posix.dirname(host.entry),
                            {
                                targets: runs({
                                    options: { cwd: root, app: { config: host.entry, build } },
                                    stacks: `the ${readProjectName(posix.dirname(host.entry))} hosting stack of ${projectName}`,
                                    inputs: [...host.inputs, ...programInputs, BUILT_INPUT],
                                    prerequisites: [...(hasPackages ? [{ projects: [projectName], target: codegen }] : []), build, ...buildsOf([program, host])],
                                    program: projectName,
                                }),
                            },
                        ]);
                        return {
                            projects: { [root]: programProject, ...hostedProjects },
                            folders: unowned.map((configFile) => posix.dirname(configFile)),
                            sources: [program.entry, ...[program, ...hostedInspections].flatMap(Struct.get('trackedFiles'))].map(escapeGlob),
                            listings: [...listings, ...[program, ...hostedInspections].flatMap(Struct.get('builders')).map((builderRoot) => posix.join(escapeGlob(builderRoot), '**/*'))],
                            installed: [...compilers, program, ...hostedInspections].flatMap(({ installed }) => installed),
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
