import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { Plugin } from '@rasm/nx/plugin';
import { Array, Cause, Effect, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const YAK_EXTENSIONS: ReadonlySet<string> = new Set(['.rhp', '.gha']);
const YAK_PLATFORMS = { darwin: 'mac', win32: 'win' } as const;
const YAK_HOSTS = Struct.keys(YAK_PLATFORMS);

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ outputPath: Plugin.outputPath, ...Struct.Record(['source', 'yakSource'], Schema.optionalKey(Schema.NonEmptyString)), yakCredential: Schema.NonEmptyString.check(Schema.isPattern(/^[A-Z_a-z]\w*$/v)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('YAK_TOKEN'))) });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/*{.csproj,.fsproj,.vbproj}',
    options: Options,
    technology: 'rhino',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { options } = context;
        const { MSBuild } = yield* Effect.promise(() => import('@rasm/nx/msbuild'));
        const { report, stamp } = yield* MSBuild.evaluate(context, missed).pipe(Effect.flatMap((analysis) => Effect.fromResult(analysis).pipe(Effect.mapError(Struct.get('error')))));
        const buildName = context.targetName('build');
        const packName = context.targetName('pack');
        const nodes = Record.fromIterableWith(report.nodes, (node) => [node.file, node] as const);
        const failures = Record.fromIterableWith(report.failures, ({ file, message }) => [file, message] as const);
        return (file: string) =>
            UndefinedOr.match(failures[file], {
                onDefined: (message) => new Cause.UnknownError(file, message),
                onUndefined: () =>
                    UndefinedOr.match(nodes[file], {
                        onUndefined: () => NxError.of({ _tag: 'Missing', expected: file }, 'MSBuild'),
                        onDefined: ({ name, targetExt, publishable, version, platforms, imports, declared }) => {
                            const root = posix.dirname(file);
                            const stamps = stamp(root, { files: [file, ...imports] });
                            const released = version !== null;
                            const outputPath = context.resolveOutput(options.outputPath, root, name).replaceAll('{version}', version ?? '');
                            const source = UndefinedOr.map(options.source, (tpl) => context.resolveOutput(tpl, root, name));
                            const configurations = Record.fromIterableWith(declared, ({ configuration }) => [configuration.toLowerCase(), {}] as const);
                            const installPlatforms = Array.match(platforms, { onEmpty: () => YAK_HOSTS, onNonEmpty: (supported) => YAK_HOSTS.filter((host) => supported.includes(host)) });
                            const yakPlatforms = installPlatforms.map((host) => YAK_PLATFORMS[host]);
                            return publishable && YAK_EXTENSIONS.has(targetExt.toLowerCase())
                                ? {
                                      projects: {
                                          [root]: {
                                              name,
                                              metadata: { technologies: ['rhino', 'yak'] },
                                              ...(released && { release: { version: { versionActionsOptions: { manifests: [posix.basename(file)], ...(options.yakSource !== undefined && { source: options.yakSource }) } } } }),
                                              targets: [
                                                  {
                                                      verb: 'pack',
                                                      technology: 'yak',
                                                      release: released,
                                                      platforms,
                                                      target: {
                                                          executor: context.executor('pack'),
                                                          cache: false,
                                                          dependsOn: [buildName],
                                                          inputs: [{ dependentTasksOutputFiles: '**/manifest.yml' }],
                                                          options: { ...(source !== undefined && { source }), outputPath, platform: Predicate.isTupleOf(yakPlatforms, 1) ? yakPlatforms[0] : 'any', outputs: [posix.join(escapeGlob(outputPath), '[!.]*.yak')] },
                                                          configurations,
                                                          metadata: { description: `Packs ${name} into a Rhino Yak archive` },
                                                      },
                                                  },
                                                  ...Array.match(installPlatforms, {
                                                      onEmpty: Array.empty,
                                                      onNonEmpty: (hosts) => [
                                                          {
                                                              verb: 'install',
                                                              technology: 'yak',
                                                              platforms: hosts,
                                                              target: {
                                                                  executor: context.executor('install'),
                                                                  options: { name },
                                                                  configurations,
                                                                  dependsOn: [packName],
                                                                  inputs: [{ dependentTasksOutputFiles: '**/[!.]*.yak' }],
                                                                  parallelism: false,
                                                                  metadata: { description: `Installs ${name} into Rhino through yak install` },
                                                              },
                                                          },
                                                          {
                                                              verb: 'dev',
                                                              technology: 'rhino',
                                                              platforms: hosts,
                                                              target: {
                                                                  executor: context.executor('dev'),
                                                                  dependsOn: [buildName],
                                                                  inputs: [{ dependentTasksOutputFiles: '**/manifest.yml' }],
                                                                  ...(source !== undefined && { options: { source } }),
                                                                  configurations,
                                                                  parallelism: false,
                                                                  metadata: { description: `Prepares ${name} publish directory for RHINO_PACKAGE_DIRS development loading` },
                                                              },
                                                          },
                                                      ],
                                                  }),
                                                  ...(released
                                                      ? [
                                                            {
                                                                ...context.publish({
                                                                    technology: 'yak',
                                                                    dependsOn: [packName],
                                                                    files: ['**/[!.]*.yak'],
                                                                    options: { commands: [`YAK_TOKEN="$${options.yakCredential}" yak push {args.file}${options.yakSource === undefined ? '' : ` --source ${quoteShellArg(options.yakSource)}`}`], credentials: [options.yakCredential] },
                                                                    description: `Publishes ${name} .yak archives to the Rhino Yak server`,
                                                                }),
                                                                platforms,
                                                            },
                                                        ]
                                                      : []),
                                              ],
                                          },
                                      },
                                      ...stamps,
                                  }
                                : stamps;
                        },
                    }),
            });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
