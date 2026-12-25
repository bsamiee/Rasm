import { basename, join, posix } from 'node:path';
import type { TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ExtensionManifest } from '@rasm/web-extension/manifest';
import { WebStoreItem } from '@rasm/web-extension/web-store/item';
import { Array, Effect, Option, Schema, Struct } from 'effect';
import { StoreCredentials } from '#/store-credentials';

// --- [VALUES] --------------------------------------------------------------------------

const VISIBLE = { dependentTasksOutputFiles: '**/[!.]*' };

// --- [TYPES] ---------------------------------------------------------------------------

const Marker = Schema.fromJsonString(Schema.Union([ExtensionManifest, Schema.Struct({ manifest_version: Schema.optionalKey(Schema.Unknown.check(Schema.makeFilter((version) => version !== 3))) })]));
const isManifest = Schema.is(ExtensionManifest);
const PackageJson = Schema.Struct({ name: Schema.NonEmptyString });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${ExtensionManifest.file}`,
    options: Schema.Struct({ outputPath: Plugin.outputPath, mediaGlob: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('**/*.media.{ts,mts,js,mjs}'))), ...StoreCredentials.fields }),
    technology: 'chrome',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { workspaceRoot, options, isProject, readJson, readProjectName, readProjectSettings, targetName } = context;
        const mediaSuites = yield* context.glob([options.mediaGlob]).pipe(
            Effect.map(([files = []]) => {
                const folders = files.map((file) => NxWorkspace.ancestorsOrSelf(posix.dirname(file)));
                const roots = Array.dedupe(folders.flatMap((ancestors) => Option.toArray(Array.findFirst(ancestors, isProject))));
                return { suites: roots.map((root) => ({ root, names: NxWorkspace.dependencyNames(readProjectSettings(root)) })), folders: Array.dedupe(folders.flat()) };
            }),
            Effect.cached,
        );
        return (file: string) =>
            NxWorkspace.decodeFile(Marker, file, { root: workspaceRoot }).pipe(
                Effect.flatMap((manifest) => {
                    const root = posix.dirname(file);
                    const owners = isProject(root) ? [] : Array.takeWhile(NxWorkspace.ancestors(root), (ancestor) => ancestor !== '.');
                    return isManifest(manifest) && !owners.some(isProject)
                        ? Effect.gen(function* () {
                              const listing = posix.join(root, WebStoreItem.file);
                              const packageName = Option.map(readJson(posix.join(root, 'package.json'), PackageJson), Struct.get('name'));
                              const { suites, folders } = Option.isSome(packageName) ? yield* mediaSuites : { suites: [], folders: [] };
                              const matched = suites.filter(({ names }) => Option.exists(packageName, (name) => names.includes(name)));
                              const folderName = basename(join(workspaceRoot, root));
                              const build = targetName('build');
                              const pack = targetName('pack');
                              const deploy = targetName('deploy');
                              const media = matched.map(({ root: suiteRoot }) => ({ projects: [readProjectName(suiteRoot)], target: pack }));
                              const versionActionsOptions = Struct.pick(options, ['credential', 'publisher']);
                              return {
                                  projects: {
                                      [root]: {
                                          name: readProjectName(root),
                                          release: { version: { versionActionsOptions } },
                                          targets: [
                                              context.pack(root, { name: `${folderName}.zip`, outputPath: options.outputPath, dependsOn: [build], metadata: { description: 'Writes the Chrome extension ZIP archive from build outputs or project sources' } }),
                                              { verb: 'attach', technology: null, target: { dependsOn: ['...', ...media], inputs: [VISIBLE] } satisfies TargetConfiguration },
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
                                                  options: versionActionsOptions,
                                                  credentials: [options.credential, options.publisher],
                                                  description: 'Uploads the Chrome extension archive to the Chrome Web Store API and submits it for review',
                                              }),
                                          ],
                                      },
                                  },
                                  folders: [...owners, ...folders],
                                  listings: Option.isSome(packageName) ? [options.mediaGlob] : [],
                              };
                          })
                        : Effect.succeed({ folders: owners });
                }),
            );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
