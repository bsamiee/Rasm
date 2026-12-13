import { basename, join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, FileSystem, Option, Schema, Struct } from 'effect';
import { Listing } from '#/listing';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Inspected = Schema.fromJsonString(Schema.Union([Manifest, Schema.Struct({ manifest_version: Schema.optionalKey(Schema.Unknown.check(Schema.makeFilter((version) => version !== 3))) })]));
const decodeInspected = Schema.decodeEffect(Inspected);
const isManifest = Schema.is(Manifest);

const PackageSummary = Schema.Struct({ name: Schema.optionalKey(Schema.NonEmptyString), ...NxWorkspace.Dependencies.fields });

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Schema.Struct({
        outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}'))),
        ...Struct.Record(['credential', 'publisher'], Schema.optionalKey(Schema.NonEmptyString)),
    }),
    technology: 'chrome',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { workspaceRoot, isProject, readJson, readProjectName } = context;
        const fs = yield* FileSystem.FileSystem;
        const members = yield* Effect.cached(
            context.glob(['**/package.json']).pipe(
                Effect.map(
                    ([files = []]) =>
                        new Map(
                            files
                                .map(posix.dirname)
                                .filter(isProject)
                                .map((root) => {
                                    const summary = readJson(posix.join(root, 'package.json'), PackageSummary);
                                    return [
                                        root,
                                        {
                                            root,
                                            projectName: readProjectName(root),
                                            packageName: summary.pipe(Option.flatMapNullishOr(Struct.get('name')), Option.getOrUndefined),
                                            names: Option.match(summary, { onNone: Array.empty, onSome: NxWorkspace.Dependencies.names }),
                                        },
                                    ] as const;
                                }),
                        ),
                ),
            ),
        );
        return Effect.fnUntraced(function* (file: string) {
            const root = posix.dirname(file);
            const listing = posix.join(root, Listing.file);
            const decoded = yield* Effect.flatMap(fs.readFileString(join(workspaceRoot, file)), (text) => Effect.mapError(decodeInspected(text), NxError.from({ _tag: 'Undecodable', files: [file] }, file)));
            return yield* isManifest(decoded)
                ? Effect.gen(function* () {
                      yield* fs.readFileString(join(workspaceRoot, listing)).pipe(
                          Effect.flatMap((text) => Listing.decode(text, listing)),
                          Effect.catchReason('PlatformError', 'NotFound', () => Effect.void),
                      );
                      const requirements = yield* members;
                      const folderName = root === '.' ? basename(workspaceRoot) : posix.basename(root);
                      const buildDependency = context.targetName('build');
                      const packTargetName = context.targetName('pack');
                      const deployTargetName = context.targetName('deploy');
                      const versionActionsOptions = Struct.pick(context.options, ['credential', 'publisher']);
                      const packageName = requirements.get(root)?.packageName;
                      const dependents = requirements
                          .values()
                          .filter((member) => member.root !== root && Array.contains(member.names, packageName))
                          .map(Struct.get('projectName'))
                          .toArray()
                          .toSorted();
                      const mediaDependsOn = Array.isReadonlyArrayNonEmpty(dependents) ? [{ projects: dependents, target: packTargetName }] : [];
                      return {
                          projects: {
                              [root]: {
                                  ...(!isProject(root) && { name: folderName }),
                                  release: { version: { versionActionsOptions } },
                                  targets: [
                                      context.pack(root, {
                                          name: `${folderName}.zip`,
                                          outputPath: context.resolveOutput(context.options.outputPath, root, isProject(root) ? undefined : folderName),
                                          dependsOn: [buildDependency],
                                          metadata: { description: 'Writes the Chrome extension ZIP archive from build outputs or project sources' },
                                      }),
                                      { verb: 'attach', target: { dependsOn: ['...', ...mediaDependsOn], inputs: [{ dependentTasksOutputFiles: '**/[!.]*' }] } satisfies TargetConfiguration },
                                      context.install({ dependsOn: [buildDependency], metadata: { description: 'Installs the unpacked Chrome extension build into the running Chrome via chrome-devtools and reloads it', help: { command: 'chrome-devtools --help', example: {} } } }),
                                      {
                                          verb: 'deploy',
                                          target: {
                                              executor: context.executor('deploy'),
                                              dependsOn: [packTargetName, ...mediaDependsOn],
                                              inputs: [{ dependentTasksOutputFiles: '**/[!.]*' }],
                                              parallelism: false,
                                              metadata: { description: 'Updates the Chrome Web Store Developer Dashboard item from store.json, PRIVACY.md, and store images, then submits for review' },
                                          } satisfies TargetConfiguration,
                                      },
                                      {
                                          verb: 'dry-run',
                                          target: {
                                              executor: context.executor('deploy'),
                                              parallelism: false,
                                              options: { dryRun: true, outputsOf: deployTargetName },
                                              metadata: { description: `Prints each change ${deployTargetName} makes over the packages and images on disk without running builds` },
                                          } satisfies TargetConfiguration,
                                      },
                                      context.publish({
                                          executor: context.executor('publish'),
                                          dependsOn: [packTargetName],
                                          files: ['**/[!.]*.zip'],
                                          options: { ...versionActionsOptions, deployTarget: deployTargetName },
                                          description: 'Uploads the Chrome extension archive to the Chrome Web Store API and submits it for review',
                                          help: `${context.exec()} nx run --help`,
                                      }),
                                  ],
                              },
                          },
                          sources: Array.dedupe([escapeGlob(file), escapeGlob(listing), ...Array.fromNullishOr(packageName).map(() => '**/package.json')]),
                      };
                  })
                : Effect.succeed({ sources: [escapeGlob(file)] });
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
