import { basename, join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Listing } from '@rasm/web-extension/listing';
import { Manifest } from '@rasm/web-extension/manifest';
import { WebStore } from '@rasm/web-extension/web-store';
import { Array, Effect, Option, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const MANIFESTS = ['package.json', 'project.json'];
const VISIBLE = { dependentTasksOutputFiles: '**/[!.]*' };

// --- [TYPES] ---------------------------------------------------------------------------

const Inspected = Schema.fromJsonString(Schema.Union([Manifest, Schema.Struct({ manifest_version: Schema.optionalKey(Schema.Unknown.check(Schema.makeFilter((version) => version !== 3))) })]));
const isManifest = Schema.is(Manifest);
const PackageSummary = Schema.Struct({ name: Schema.optionalKey(Schema.NonEmptyString), ...NxWorkspace.dependencyFields });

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
            Effect.map(([files = []]) => {
                const folders = files.map((file) => NxWorkspace.ancestorsOrSelf(posix.dirname(file)));
                const roots = Array.dedupe(folders.flatMap((held) => Option.toArray(Array.findFirst(held, isProject))));
                return {
                    suites: roots.map((root) => ({ root, names: Option.match(readJson(posix.join(root, 'package.json'), PackageSummary), { onNone: Array.empty<string>, onSome: NxWorkspace.dependencyNames }) })),
                    sources: [...NxWorkspace.MANIFESTS, ...Array.cartesianWith(Array.dedupe(folders.flat()).map(escapeGlob), MANIFESTS, posix.join)],
                };
            }),
            Effect.cached,
        );
        return (file: string) =>
            NxWorkspace.decodeFile(Inspected, file, { root: workspaceRoot }).pipe(
                Effect.flatMap((manifest) => {
                    const root = posix.dirname(file);
                    const owners = isProject(root) ? [] : Array.takeWhile(NxWorkspace.ancestors(root), (at) => at !== '.');
                    const manifests = Array.cartesianWith(owners.map(escapeGlob), MANIFESTS, posix.join);
                    return isManifest(manifest) && !owners.some(isProject)
                        ? Effect.gen(function* () {
                              const listing = posix.join(root, Listing.file);
                              const packageFile = posix.join(root, 'package.json');
                              const packageName = readJson(packageFile, PackageSummary).pipe(Option.flatMapNullishOr(Struct.get('name')));
                              const media = Option.isSome(packageName) ? yield* mediaSuites : { suites: [], sources: [] };
                              const matched = media.suites.filter(({ names }) => Option.exists(packageName, (name) => names.includes(name)));
                              const folderName = basename(join(workspaceRoot, root));
                              const build = targetName('build');
                              const pack = targetName('pack');
                              const deploy = targetName('deploy');
                              const packs = matched.map(({ root: at }) => ({ projects: [readProjectName(at)], target: pack }));
                              const versionActionsOptions = Struct.pick(options, ['credential', 'publisher']);
                              return {
                                  projects: {
                                      [root]: {
                                          name: readProjectName(root),
                                          release: { version: { versionActionsOptions } },
                                          targets: [
                                              context.pack(root, { name: `${folderName}.zip`, outputPath: options.outputPath, dependsOn: [build], metadata: { description: 'Writes the Chrome extension ZIP archive from build outputs or project sources' } }),
                                              { verb: 'attach', target: { dependsOn: ['...', ...packs], inputs: [VISIBLE] } satisfies TargetConfiguration },
                                              context.install({ dependsOn: [build], metadata: { description: 'Loads the unpacked Chrome extension build into the running Chrome via chrome-devtools', help: Plugin.help('chrome-devtools --help') } }),
                                              {
                                                  verb: 'deploy',
                                                  target: {
                                                      executor: context.executor('deploy'),
                                                      dependsOn: [pack, ...packs],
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
                                  sources: [...media.sources, ...manifests],
                                  listings: Option.isSome(packageName) ? [options.mediaGlob] : [],
                              };
                          })
                        : Effect.succeed({ sources: manifests });
                }),
            );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
