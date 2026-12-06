import { join, posix } from 'node:path';
import { escapeGlob, normalizePath } from '@nx/devkit';
import { createPlugin } from '@rasm/nx/plugin';
import { Cause, Effect, FileSystem, Option, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_MARKETPLACE = '.claude-plugin/marketplace.json';

// --- [MODELS] --------------------------------------------------------------------------

const JsonDocument = Schema.fromJsonString(Schema.Unknown);
const ProjectName = Schema.Struct({ name: Schema.NonEmptyString });
const PackageNxName = Schema.Struct({ nx: ProjectName });
const PluginManifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.optionalKey(Schema.NonEmptyString) }));

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.NonEmptyString),
    marketplace: Schema.optionalKey(Schema.NonEmptyString),
    packTargetName: Schema.optionalKey(Schema.NonEmptyString),
    installTargetName: Schema.optionalKey(Schema.NonEmptyString),
    cleanTargetName: Schema.optionalKey(Schema.NonEmptyString),
    attachTargetName: Schema.optionalKey(Schema.NonEmptyString),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: '**/.claude-plugin/plugin.json',
    options: Options,
    technology: 'claude-code',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (file, options, { workspaceRoot, input, isProject, nxExecutor, readJson, resolveOutput }) {
        const fs = yield* FileSystem.FileSystem;
        const root = posix.dirname(posix.dirname(file));
        const { name: pluginName, version } = yield* fs.readFileString(join(workspaceRoot, file)).pipe(
            Effect.flatMap(Schema.decodeEffect(PluginManifest)),
            Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)),
        );
        const packageFile = posix.join(root, 'package.json');
        const pkg = yield* fs.readFileString(join(workspaceRoot, packageFile)).pipe(
            Effect.flatMap((text) => Schema.decodeEffect(JsonDocument)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${packageFile} does not decode`)))),
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
        if (version === undefined && Option.isNone(pkg)) {
            return { projects: {}, sources: [escapeGlob(file)], installed: [join(workspaceRoot, packageFile)] };
        }
        const marketplaceFile = posix.normalize(normalizePath(options.marketplace ?? DEFAULT_MARKETPLACE)).replaceAll(/^\/+|\/+$/gu, '');
        const projectFile = posix.join(root, 'project.json');
        const [hasMarketplace, hasProjectFile] = yield* Effect.all([fs.exists(join(workspaceRoot, marketplaceFile)), fs.exists(join(workspaceRoot, projectFile))], { concurrency: 'unbounded' });
        const marketplaceDir = posix.dirname(marketplaceFile);
        const marketplaceRoot = posix.basename(marketplaceDir) === '.claude-plugin' ? posix.dirname(marketplaceDir) : marketplaceDir;
        const projectName = readJson(projectFile, ProjectName).pipe(
            Option.map(Struct.get('name')),
            Option.orElse(() => Option.flatMap(pkg, Schema.decodeUnknownOption(PackageNxName)).pipe(Option.map(({ nx }) => nx.name))),
            Option.orElse(() => Option.flatMap(pkg, Schema.decodeUnknownOption(ProjectName)).pipe(Option.map(Struct.get('name')))),
            Option.getOrElse(() => pluginName),
        );
        const outputPath = resolveOutput(options.outputPath ?? '{projectRoot}', root, projectName);
        const archiveName = `${pluginName}.zip`;
        const sourceInput = input(root);
        const targets = [
            ...(version === undefined
                ? []
                : [
                      {
                          verb: 'pack',
                          release: true,
                          target: {
                              executor: nxExecutor('package'),
                              dependsOn: ['build{,--*}'],
                              cache: true,
                              inputs: [sourceInput, `^${sourceInput}`, { dependentTasksOutputFiles: '**/*' }],
                              outputs: [posix.join('{workspaceRoot}', escapeGlob(outputPath), escapeGlob(archiveName))],
                              options: { outputPath, name: archiveName },
                              metadata: {
                                  description: `Packs ${pluginName} into ${archiveName}`,
                                  help: { command: 'claude plugin validate --help', example: {} },
                              },
                          },
                      },
                  ]),
            {
                verb: 'install',
                target: {
                    executor: nxExecutor('run'),
                    dependsOn: ['build{,--*}'],
                    options: {
                        commands: [['claude', 'plugin', 'install', pluginName, ...(hasMarketplace ? ['--marketplace', marketplaceRoot] : [])]],
                        cwd: '.',
                    },
                    metadata: {
                        description: `Installs ${pluginName} through claude plugin install`,
                        help: { command: 'claude plugin install --help', example: { args: ['--scope', 'project'] } },
                    },
                },
            },
        ];
        return {
            projects: {
                [root]: {
                    ...(!isProject(root) && { name: projectName }),
                    ...(version !== undefined && {
                        release: {
                            ...(options.marketplace !== undefined && { version: { versionActionsOptions: { marketplace: marketplaceFile } } }),
                        },
                    }),
                    targets,
                },
            },
            sources: [escapeGlob(file), ...(Option.isSome(pkg) ? [escapeGlob(packageFile)] : []), ...(hasProjectFile ? [escapeGlob(projectFile)] : []), ...(hasMarketplace ? [escapeGlob(marketplaceFile)] : [])],
            installed: [...(Option.isNone(pkg) ? [join(workspaceRoot, packageFile)] : []), ...(hasProjectFile ? [] : [join(workspaceRoot, projectFile)]), ...(hasMarketplace ? [] : [join(workspaceRoot, marketplaceFile)])],
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
