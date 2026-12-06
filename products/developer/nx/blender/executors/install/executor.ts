import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Cause, Config, Console, Effect, FileSystem, Option, Path, Schema } from 'effect';
import { manifest } from '#/manifest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        manifest: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to blender_manifest.toml of the extension' }),
        blenderBin: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Path or executable name for Blender, defaulting to BLENDER_BIN or blender' })),
    }).annotate({
        description: 'Installs the packed Blender extension archive matching the host platform through blender --command extension install-file',
    }),
    function* ({ manifest: manifestFile, blenderBin, __unparsed__: words }, { files, project, root, targetName = 'install' }) {
        const [fs, path, configuredBin] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('BLENDER_BIN'))]);
        const declared = yield* manifest.parse(yield* fs.readFileString(path.resolve(root, manifestFile)), manifestFile);
        const matching = yield* manifest.matchArchives(root, yield* files, declared, `${project.name}:${targetName}`);
        const binary = blenderBin ?? Option.getOrElse(configuredBin, () => 'blender');
        const expected = new RegExp(`^STATUS (Installed|Reinstalled) "${RegExp.escape(declared.id)}"$`, 'mu');
        yield* Effect.forEach(
            matching,
            Effect.fnUntraced(function* ({ at }) {
                const { stdout } = yield* run([binary, '--command', 'extension', 'install-file', '--repo', 'user_default', '--enable', at, ...words]);
                if (!expected.test(stdout)) {
                    return yield* new Cause.UnknownError(stdout, `${at}: blender exited 0 without installing it: ${stdout.trim()}`);
                }
                yield* Console.log(`installed: ${at} through ${binary} --command extension install-file`);
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
