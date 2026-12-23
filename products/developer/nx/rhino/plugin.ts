import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Array, Effect, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const YAK_EXTENSIONS: ReadonlySet<string> = new Set(['.rhp', '.gha']);
const YAK_PLATFORMS: Record.ReadonlyRecord<string, 'mac' | 'win'> = { darwin: 'mac', win32: 'win' };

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
        const { options, workspaceRoot } = context;
        const { MSBuild } = yield* Effect.promise(() => import('@rasm/nx/msbuild'));
        return Result.match(yield* MSBuild.evaluate(workspaceRoot, missed), {
            onFailure:
                ({ stamp }) =>
                (file: string) =>
                    stamp(posix.dirname(file), { files: [file] }),
            onSuccess: ({ report, stamp }) => {
                const buildName = context.targetName('build');
                const packName = context.targetName('pack');
                const nodes = Record.fromIterableWith(report.nodes, (node) => [node.file, node] as const);
                const failed = new Set(report.failures.map(Struct.get('file')));
                return (file: string) =>
                    failed.has(file)
                        ? undefined
                        : UndefinedOr.match(nodes[file], {
                              onUndefined: () => stamp(posix.dirname(file), { files: [file] }),
                              onDefined: ({ name, targetExt, publishable, version, platforms, imports }) => {
                                  const root = posix.dirname(file);
                                  const stamps = stamp(root, { files: [file, ...imports] });
                                  const released = version !== null;
                                  const outputPath = context.resolveOutput(options.outputPath, root, name).replaceAll('{version}', version ?? '');
                                  const yakPlatforms = Array.flatMapNullishOr(platforms, (os) => YAK_PLATFORMS[os]);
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
                                                            platforms: platforms.length === 1 ? platforms : [],
                                                            target: {
                                                                executor: context.executor('pack'),
                                                                cache: false,
                                                                dependsOn: [buildName],
                                                                inputs: ['default', { dependentTasksOutputFiles: '**/*', transitive: true }, context.platformInput, { runtime: 'yak version' }],
                                                                options: { ...(options.source !== undefined && { source: context.resolveOutput(options.source, root, name) }), outputPath, platform: Predicate.isTupleOf(yakPlatforms, 1) ? yakPlatforms[0] : 'any', outputs: [posix.join(escapeGlob(outputPath), '*.yak')] },
                                                                metadata: { description: `Packs ${name} into a Rhino Yak archive` },
                                                            },
                                                        },
                                                        {
                                                            verb: 'install',
                                                            technology: 'yak',
                                                            target: { executor: context.executor('install'), options: { name }, dependsOn: [packName], inputs: [{ dependentTasksOutputFiles: '**/[!.]*.yak' }], parallelism: false, metadata: { description: `Installs ${name} into Rhino through yak install` } },
                                                        },
                                                        {
                                                            verb: 'dev',
                                                            technology: 'rhino',
                                                            target: {
                                                                executor: context.executor('dev'),
                                                                dependsOn: [buildName],
                                                                inputs: [{ dependentTasksOutputFiles: '**/*' }],
                                                                ...(options.source !== undefined && { options: { source: context.resolveOutput(options.source, root, name) } }),
                                                                parallelism: false,
                                                                metadata: { description: `Prepares ${name} publish directory for RHINO_PACKAGE_DIRS development loading` },
                                                            },
                                                        },
                                                        ...(released
                                                            ? [
                                                                  context.publish({
                                                                      technology: 'yak',
                                                                      dependsOn: [packName],
                                                                      files: ['**/[!.]*.yak'],
                                                                      options: { commands: [`YAK_TOKEN="$${options.yakCredential}" yak push {args.file}${options.yakSource === undefined ? '' : ` --source ${quoteShellArg(options.yakSource)}`}`], credentials: [options.yakCredential] },
                                                                      description: `Publishes ${name} .yak archives to the Rhino Yak server`,
                                                                  }),
                                                              ]
                                                            : []),
                                                    ],
                                                },
                                            },
                                            ...stamps,
                                        }
                                      : stamps;
                              },
                          });
            },
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
