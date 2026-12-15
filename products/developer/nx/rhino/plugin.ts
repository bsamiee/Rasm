import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Option, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECTS: readonly string[] = ['.csproj', '.fsproj', '.vbproj'];
const YAK_EXTENSIONS: ReadonlySet<string> = new Set(['.rhp', '.gha']);
const YAK_PLATFORMS: Record.ReadonlyRecord<string, 'mac' | 'win'> = { darwin: 'mac', win32: 'win' };

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        outputPath: Plugin.outputPath,
        ...Struct.Record(['source', 'yakSource'], Schema.optionalKey(Schema.NonEmptyString)),
        yakCredential: Schema.NonEmptyString.check(Schema.isPattern(/^[A-Za-z_]\w*$/u)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('YAK_TOKEN'))),
    }),
) {}

const decodeReport = Schema.decodeEffect(
    Schema.fromJsonString(
        Schema.Struct({
            nodes: Schema.Array(
                Schema.Struct({
                    ...Struct.Record(['file', 'name', 'targetExt'], Schema.String),
                    publishable: Schema.Boolean,
                    version: Schema.NullOr(Schema.String),
                    ...Struct.Record(['platforms', 'imports'], Schema.Array(Schema.String)),
                }),
            ),
            variables: Schema.Array(Schema.String),
        }),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/*{${PROJECTS.join(',')}}`,
    options: Options,
    technology: 'rhino',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { options, workspaceRoot } = context;
        const { Analyzer } = yield* Effect.promise(() => import('@rasm/nx-dotnet/analyzer'));
        const evaluation = yield* Analyzer.evaluate(workspaceRoot, missed);
        const buildName = context.targetName('build');
        const packName = context.targetName('pack');
        const table = yield* Result.match(evaluation, {
            onFailure: () => Effect.succeed(Record.fromIterableWith(missed, (file) => [file, { sources: [escapeGlob(file), escapeGlob(context.relativize(Analyzer.packaged))], executables: ['dotnet'] }] as const)),
            onSuccess: Effect.fnUntraced(function* ({ analyzer, stdout, installed, sources }) {
                const report = yield* decodeReport(stdout).pipe(Effect.catchTag('SchemaError', (error) => new Cause.UnknownError(error, `${context.relativize(analyzer)} report unreadable: ${error.message}`)));
                const missedSet = new Set(missed);
                return Record.fromIterableWith(
                    report.nodes.filter(({ file }) => missedSet.has(file)),
                    ({ file, name, targetExt, publishable, version, platforms, imports }) => {
                        const root = posix.dirname(file);
                        const stamps = {
                            sources: Array.dedupe([...NxWorkspace.ancestorsOrSelf(root).map((at) => posix.join(escapeGlob(at), Analyzer.settings)), ...[file, ...imports].map(escapeGlob), ...sources]),
                            installed,
                            executables: ['dotnet'],
                            environment: Array.dedupe(['DOTNET_ROOT', ...report.variables]),
                        };
                        const isYak = publishable && YAK_EXTENSIONS.has(targetExt.toLowerCase());
                        const released = isYak && version !== null;
                        const outputPath = context.resolveOutput(options.outputPath, root, name).replaceAll('{version}', version ?? '');
                        const yakPlatform = Option.all(platforms.map(NxWorkspace.platform)).pipe(
                            Option.map((systems) => Array.dedupe(Array.flatMapNullishOr(systems, (os) => YAK_PLATFORMS[os]))),
                            Option.filter(Predicate.isTupleOf(1)),
                            Option.map(Array.headNonEmpty),
                            Option.getOrElse(() => 'any' as const),
                        );
                        const resolvedSource = UndefinedOr.map(options.source, (template) => context.resolveOutput(template, root, name));
                        const pushCommand =
                            options.yakCredential === 'YAK_TOKEN'
                                ? (['yak', 'push', '{args.file}', ...(options.yakSource === undefined ? [] : ['--source', options.yakSource])] as const)
                                : `YAK_TOKEN="$${options.yakCredential}" yak push {args.file}${options.yakSource === undefined ? '' : ` --source ${quoteShellArg(options.yakSource)}`}`;
                        return [
                            file,
                            isYak
                                ? {
                                      projects: {
                                          [root]: {
                                              name,
                                              metadata: { technologies: ['rhino', 'yak'] },
                                              ...(released && {
                                                  release: {
                                                      version: {
                                                          versionActionsOptions: {
                                                              manifests: [posix.basename(file)],
                                                              ...(options.yakSource !== undefined && { source: options.yakSource }),
                                                          },
                                                      },
                                                  },
                                              }),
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
                                                          options: {
                                                              ...(resolvedSource !== undefined && { source: resolvedSource }),
                                                              outputPath,
                                                              platform: yakPlatform,
                                                              outputs: [posix.join(escapeGlob(outputPath), '*.yak')],
                                                          },
                                                          metadata: { description: `Packs ${name} into a Rhino Yak archive` },
                                                      },
                                                  },
                                                  {
                                                      verb: 'install',
                                                      technology: 'yak',
                                                      target: {
                                                          executor: context.executor('install'),
                                                          options: { name },
                                                          dependsOn: [packName],
                                                          inputs: [{ dependentTasksOutputFiles: '**/[!.]*.yak' }],
                                                          parallelism: false,
                                                          metadata: { description: `Installs ${name} into Rhino through yak install` },
                                                      },
                                                  },
                                                  ...(released
                                                      ? [
                                                            context.publish({
                                                                technology: 'yak',
                                                                dependsOn: [packName],
                                                                files: ['**/[!.]*.yak'],
                                                                options: { commands: [pushCommand], credentials: [options.yakCredential] },
                                                                description: `Publishes ${name} .yak archives to the Rhino Yak server`,
                                                            }),
                                                        ]
                                                      : []),
                                              ],
                                          },
                                      },
                                      ...stamps,
                                  }
                                : stamps,
                        ] as const;
                    },
                );
            }),
        });
        return (file: string) => table[file];
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
