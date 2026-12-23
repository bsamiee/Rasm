import { basename, join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace, WorkspaceDependencies } from '@rasm/nx/workspace';
import { Listing } from '@rasm/web-extension/listing';
import { Manifest } from '@rasm/web-extension/manifest';
import { WebStore } from '@rasm/web-extension/web-store';
import { Array, Effect, Option, Order, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const VISIBLE = { dependentTasksOutputFiles: '**/[!.]*' };

// --- [TYPES] ---------------------------------------------------------------------------

const Inspected = Schema.fromJsonString(Schema.Union([Manifest, Schema.Struct({ manifest_version: Schema.optionalKey(Schema.Unknown.check(Schema.makeFilter((version) => version !== 3))) })]));
const isManifest = Schema.is(Manifest);
const PackageSummary = Schema.Struct({ name: Schema.optionalKey(Schema.NonEmptyString), ...WorkspaceDependencies.fields });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Schema.Struct({ outputPath: Plugin.outputPath, mediaGlob: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('**/*.media.{ts,mts,js,mjs}'))), ...WebStore.Names.fields }),
    technology: 'chrome',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { workspaceRoot, options, isProject, readJson, readProjectName, targetName } = context;
        const mediaSuites = yield* context.glob([options.mediaGlob]).pipe(
            Effect.map(([files = []]) =>
                Array.dedupe(files.flatMap((file) => Option.toArray(Array.findFirst(NxWorkspace.ancestorsOrSelf(posix.dirname(file)), isProject)))).map((root) => {
                    const file = posix.join(root, 'package.json');
                    return { root, file, names: Option.match(readJson(file, PackageSummary), { onNone: Array.empty<string>, onSome: WorkspaceDependencies.names }) };
                }),
            ),
            Effect.cached,
        );
        return (file: string) =>
            NxWorkspace.decodeFile(Inspected, file, { root: workspaceRoot }).pipe(
                Effect.flatMap((manifest) =>
                    isManifest(manifest)
                        ? Effect.gen(function* () {
                              const root = posix.dirname(file);
                              const listing = posix.join(root, Listing.file);
                              const packageFile = posix.join(root, 'package.json');
                              const packageName = readJson(packageFile, PackageSummary).pipe(Option.flatMapNullishOr(Struct.get('name')));
                              const suites = Option.isSome(packageName) ? yield* mediaSuites : [];
                              const matched = suites.filter(({ root: at, names }) => at !== root && Option.exists(packageName, (name) => names.includes(name)));
                              const dependents = Array.sort(
                                  matched.map(({ root: at }) => readProjectName(at)),
                                  Order.String,
                              );
                              const folderName = basename(join(workspaceRoot, root));
                              const build = targetName('build');
                              const pack = targetName('pack');
                              const deploy = targetName('deploy');
                              const media = Array.isReadonlyArrayNonEmpty(dependents) ? [{ projects: dependents, target: pack }] : [];
                              const versionActionsOptions = Struct.pick(options, ['credential', 'publisher']);
                              return {
                                  projects: {
                                      [root]: {
                                          ...(!isProject(root) && { name: folderName }),
                                          release: { version: { versionActionsOptions } },
                                          targets: [
                                              context.pack(root, { name: `${folderName}.zip`, outputPath: options.outputPath, ...(!isProject(root) && { projectName: folderName }), dependsOn: [build], metadata: { description: 'Writes the Chrome extension ZIP archive from build outputs or project sources' } }),
                                              { verb: 'attach', target: { dependsOn: ['...', ...media], inputs: [VISIBLE] } satisfies TargetConfiguration },
                                              context.install({ dependsOn: [build], metadata: { description: 'Loads the unpacked Chrome extension build into the running Chrome via chrome-devtools', help: Plugin.help('chrome-devtools --help') } }),
                                              {
                                                  verb: 'deploy',
                                                  target: {
                                                      executor: context.executor('deploy'),
                                                      dependsOn: [pack, ...media],
                                                      inputs: [NxWorkspace.fileset(listing), NxWorkspace.fileset(root, 'PRIVACY.md'), VISIBLE],
                                                      parallelism: false,
                                                      metadata: { description: 'Updates the Chrome Web Store Developer Dashboard item from store.json, PRIVACY.md, and store images, then submits for review' },
                                                  } satisfies TargetConfiguration,
                                              },
                                              {
                                                  verb: 'dry-run',
                                                  target: {
                                                      executor: context.executor('deploy'),
                                                      inputs: [NxWorkspace.fileset(listing), NxWorkspace.fileset(root, 'PRIVACY.md')],
                                                      parallelism: false,
                                                      options: { dryRun: true, outputsOf: deploy },
                                                      metadata: { description: `Prints each change ${deploy} makes over the packages and images on disk without running builds` },
                                                  } satisfies TargetConfiguration,
                                              },
                                              context.publish({
                                                  executor: context.executor('publish'),
                                                  dependsOn: [pack],
                                                  files: ['**/[!.]*.zip'],
                                                  options: { ...versionActionsOptions, deployTarget: deploy },
                                                  credentials: [options.credential, options.publisher],
                                                  description: 'Uploads the Chrome extension archive to the Chrome Web Store API and submits it for review',
                                                  help: `${context.exec()} nx run --help`,
                                              }),
                                          ],
                                      },
                                  },
                                  sources: [file, packageFile, ...suites.map(Struct.get('file')), ...matched.map(({ root: at }) => posix.join(at, 'project.json'))].map(escapeGlob),
                                  listings: Option.isSome(packageName) ? [options.mediaGlob] : [],
                              };
                          })
                        : Effect.succeed({ sources: [escapeGlob(file)] }),
                ),
            );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
