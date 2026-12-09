import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { paths } from '@rasm/nx/workspace/paths';
import { Cause, Effect, FileSystem, Option, Schema } from 'effect';
import { Manifest } from '#/manifest';
import { Marketplace } from '#/marketplace';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}'))),
    marketplace: Marketplace.Location,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Options,
    technology: 'claude-code',
    versionActions: true,
    nodes: (_missed, { options, workspaceRoot, isProject, nxExecutor, targetGlob, readJson, readProjectName, resolveOutput, pack }) =>
        Effect.fnUntraced(function* (file) {
            const fs = yield* FileSystem.FileSystem;
            const root = posix.dirname(posix.dirname(file));
            const [packageFile, marketplace] = [posix.join(root, 'package.json'), paths.normalizeRoot(options.marketplace)];
            const [{ name, version }, listed] = yield* Effect.all([
                fs.readFileString(join(workspaceRoot, file)).pipe(
                    Effect.flatMap(Schema.decodeEffect(Manifest.Json)),
                    Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)),
                ),
                fs.exists(join(workspaceRoot, marketplace)),
            ]);
            const [projectName, archive] = [readProjectName(root, name), `${name}.zip`];
            const outputPath = resolveOutput(options.outputPath, root, projectName);
            return {
                projects: {
                    ...((version !== undefined || Option.isSome(readJson(packageFile, Schema.Unknown))) && {
                        [root]: {
                            ...(!isProject(root) && { name: projectName }),
                            ...(version !== undefined && { release: { version: { versionActionsOptions: { marketplace } } } }),
                            targets: [
                                ...(version === undefined ? [] : [pack(root, { name: archive, outputPath, dependsOn: [targetGlob('build')], metadata: { description: `Packs ${name} into ${archive}`, help: { command: 'claude plugin validate --help', example: {} } } })]),
                                {
                                    verb: 'install',
                                    target: {
                                        executor: nxExecutor('run'),
                                        dependsOn: [targetGlob('build')],
                                        options: { commands: [['claude', 'plugin', 'install', name, ...(listed ? ['--marketplace', Marketplace.source(marketplace)] : [])]], cwd: '.' },
                                        metadata: { description: `Installs ${name} through claude plugin install`, help: { command: 'claude plugin install --help', example: { args: ['--scope', 'project'] } } },
                                    },
                                },
                            ],
                        },
                    }),
                },
                sources: [file, packageFile, posix.join(root, 'project.json'), marketplace].map(escapeGlob),
            };
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
