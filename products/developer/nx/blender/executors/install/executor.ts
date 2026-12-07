import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Config, Console, Effect, FileSystem, Iterable, Option, Path, Schema, String } from 'effect';
import { BlenderError } from '#/errors';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Status = Schema.Literals(['Installed', 'Reinstalled']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const installBlender = executor(
    Schema.Struct({
        manifest: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to blender_manifest.toml of the extension' }),
        blenderBin: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Path or executable name for Blender, defaulting to BLENDER_BIN or blender' })),
    }).annotate({
        description: 'Installs the packed Blender extension archive matching the host platform through blender --command extension install-file',
    }),
    function* ({ manifest, blenderBin, __unparsed__ }, { files, project, root, targetName = 'install' }) {
        const [fs, path, environment] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('BLENDER_BIN'))]);
        const declared = yield* Manifest.parse(yield* fs.readFileString(path.resolve(root, manifest)), manifest);
        const binary = blenderBin ?? Option.getOrElse(environment, () => 'blender');
        const installed = Schema.is(Schema.TemplateLiteral(['STATUS ', Status, ' "', declared.id, '"']));
        yield* Effect.forEach(
            yield* declared.archives(root, yield* files, `${project.name}:${targetName}`),
            (archive) =>
                run([binary, '--command', 'extension', 'install-file', '--repo', 'user_default', '--enable', archive, ...__unparsed__]).pipe(
                    Effect.filterOrFail(
                        ({ stdout }) => Iterable.some(String.linesIterator(stdout), installed),
                        ({ stdout }) => BlenderError.of({ _tag: 'Refused', output: String.trim(stdout) }, archive)(),
                    ),
                    Effect.andThen(Console.log(`installed: ${archive} through ${binary} --command extension install-file`)),
                ),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installBlender };
