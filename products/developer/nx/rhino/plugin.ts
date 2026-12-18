import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECTS: readonly string[] = ['.csproj', '.fsproj', '.vbproj'];
const YAK_EXTENSIONS: ReadonlySet<string> = new Set(['.rhp', '.gha']);
const YAK_PLATFORMS: Record.ReadonlyRecord<string, 'mac' | 'win'> = { darwin: 'mac', win32: 'win' };

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({ outputPath: Plugin.outputPath, ...Struct.Record(['source', 'yakSource'], Schema.optionalKey(Schema.NonEmptyString)), yakCredential: Schema.NonEmptyString.check(Schema.isPattern(/^[A-Z_a-z]\w*$/v)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('YAK_TOKEN'))) }),
) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/*{${PROJECTS.join(',')}}`,
    options: Options,
    technology: 'rhino',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { options, workspaceRoot } = context;
        const { MSBuild } = yield* Effect.promise(() => import('@rasm/nx/msbuild'));
        const { report, stamp } = yield* MSBuild.evaluate(workspaceRoot, missed);
        const buildName = context.targetName('build');
        const packName = context.targetName('pack');
        const nodes = Record.fromIterableWith(report.nodes, (node) => [node.file, node] as const);
        const failed: ReadonlySet<string> = new Set(report.failures.map(Struct.get('file')));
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
                          const yakPlatform = Option.all(platforms.map(NxWorkspace.platform)).pipe(
                              Option.map((systems) => Array.dedupe(Array.flatMapNullishOr(systems, (os) => YAK_PLATFORMS[os]))),
                              Option.filter(Predicate.isTupleOf(1)),
                              Option.map(Array.headNonEmpty),
                              Option.getOrElse(() => 'any' as const),
                          );
                          const resolvedSource = UndefinedOr.map(options.source, (template) => context.resolveOutput(template, root, name));
                          const pushCommand = `YAK_TOKEN="$${options.yakCredential}" yak push {args.file}${options.yakSource === undefined ? '' : ` --source ${quoteShellArg(options.yakSource)}`}`;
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
                                                    target: {
                                                        executor: context.executor('pack'),
                                                        cache: true,
                                                        dependsOn: [buildName],
                                                        inputs: ['default', { dependentTasksOutputFiles: '**/*', transitive: true }, context.platformInput, { runtime: 'yak version' }],
                                                        options: { ...(resolvedSource !== undefined && { source: resolvedSource }), outputPath, platform: yakPlatform, outputs: [posix.join(escapeGlob(outputPath), '*.yak')] },
                                                        metadata: { description: `Packs ${name} into a Rhino Yak archive` },
                                                    },
                                                },
                                                {
                                                    verb: 'install',
                                                    technology: 'yak',
                                                    target: { executor: context.executor('install'), options: { name }, dependsOn: [packName], inputs: [{ dependentTasksOutputFiles: '**/[!.]*.yak' }], parallelism: false, metadata: { description: `Installs ${name} into Rhino through yak install` } },
                                                },
                                                ...(released ? [context.publish({ technology: 'yak', dependsOn: [packName], files: ['**/[!.]*.yak'], options: { commands: [pushCommand], credentials: [options.yakCredential] }, description: `Publishes ${name} .yak archives to the Rhino Yak server` })] : []),
                                            ],
                                        },
                                    },
                                    ...stamps,
                                }
                              : stamps;
                      },
                  });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
