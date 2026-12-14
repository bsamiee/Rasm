import { basename, join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Order, Schema, Struct } from 'effect';
import { Listing } from '#/listing';
import { Manifest } from '#/manifest';
import { WebStore } from '#/web-store';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VISIBLE = { dependentTasksOutputFiles: '**/[!.]*' };

// --- [MODELS] --------------------------------------------------------------------------

const Inspected = Schema.fromJsonString(Schema.Union([Manifest, Schema.Struct({ manifest_version: Schema.optionalKey(Schema.Unknown.check(Schema.makeFilter((version) => version !== 3))) })]));
const isManifest = Schema.is(Manifest);

const PackageSummary = Schema.Struct({ name: Schema.optionalKey(Schema.NonEmptyString), ...NxWorkspace.Dependencies.fields });

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Schema.Struct({
        outputPath: Plugin.outputPath,
        ...WebStore.Names.fields,
    }),
    technology: 'chrome',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { workspaceRoot, options, isProject, readJson, readProjectName, targetName } = context;
        const members = yield* context.glob(['**/package.json']).pipe(
            Effect.map(([files = []]) =>
                files
                    .map(posix.dirname)
                    .filter(isProject)
                    .flatMap((root) => Option.toArray(readJson(posix.join(root, 'package.json'), PackageSummary)).map((summary) => ({ root, projectName: readProjectName(root), names: NxWorkspace.Dependencies.names(summary) }))),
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
                              yield* NxWorkspace.decodeOptionalFile(Listing.Json, listing, { root: workspaceRoot, ...Listing.decoding });
                              const packageName = readJson(posix.join(root, 'package.json'), PackageSummary).pipe(Option.flatMapNullishOr(Struct.get('name')));
                              const matchedDependents = (yield* members).filter(({ root: at, names }) => at !== root && Option.exists(packageName, (name) => names.includes(name)));
                              const dependents = Array.sort(matchedDependents.map(Struct.get('projectName')), Order.String);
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
                                              context.pack(root, {
                                                  name: `${folderName}.zip`,
                                                  outputPath: options.outputPath,
                                                  ...(!isProject(root) && { projectName: folderName }),
                                                  dependsOn: [build],
                                                  metadata: { description: 'Writes the Chrome extension ZIP archive from build outputs or project sources' },
                                              }),
                                              { verb: 'attach', target: { dependsOn: ['...', ...media], inputs: [VISIBLE] } satisfies TargetConfiguration },
                                              context.install({ dependsOn: [build], metadata: { description: 'Installs the unpacked Chrome extension build into the running Chrome via chrome-devtools and reloads it', help: Plugin.help('chrome-devtools --help') } }),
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
                                                  description: 'Uploads the Chrome extension archive to the Chrome Web Store API and submits it for review',
                                                  help: `${context.exec()} nx run --help`,
                                              }),
                                          ],
                                      },
                                  },
                                  sources: Array.dedupe([escapeGlob(file), escapeGlob(listing), ...Option.toArray(packageName).map(() => escapeGlob(posix.join(root, 'package.json'))), ...matchedDependents.map(({ root: at }) => escapeGlob(posix.join(at, 'package.json')))]),
                                  listings: Option.isSome(packageName) ? ['**/package.json'] : [],
                              };
                          })
                        : Effect.succeed({ sources: [escapeGlob(file)] }),
                ),
            );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
