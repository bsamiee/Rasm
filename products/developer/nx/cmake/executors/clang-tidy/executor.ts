import { join } from 'node:path';
import { executor, spawn } from '@rasm/nx/runtime';
import { Array, Effect, Schema } from 'effect';
import { configure } from '#/file-api';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        presets: Schema.NonEmptyArray(Schema.Struct({ configure: Schema.String, build: Schema.NonEmptyArray(Schema.String) })).annotate({
            description: 'Configure presets with their cmake --build preset or folder, run in order, a failed one stopping no later one',
        }),
        fixes: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Builds in clang-tidy-fixes of each build folder with findings as warnings, and applies the fixes before the next preset' }),
    }).annotate({
        description: 'Configures a CMake tree under each preset with cmake --preset, then builds the targets of the project there with the CMAKE_<LANG>_CLANG_TIDY launchers of the preset, words after -- reaching the last command of each preset',
    }),
    function* ({ tree, presets, fixes, __unparsed__: words }, context) {
        yield* Effect.validate(
            presets,
            Effect.fnUntraced(function* ({ configure: preset, build }) {
                const { folder, tidy, targets } = yield* configure(context, tree, preset, []);
                const built = ['--target', ...(yield* targets)];
                const fixing = join(folder, 'clang-tidy-fixes');
                const exported = join(fixing, 'fixes');
                const commands: readonly Array.NonEmptyReadonlyArray<string>[] =
                    fixes === undefined
                        ? [['cmake', '--build', ...build, ...built, ...words]]
                        : [
                              ['cmake', '--preset', preset, '-B', fixing, ...tidy.flatMap(({ variable, launcher }) => [`-D${variable}=${launcher};--warnings-as-errors=-*`, `-D${variable}_EXPORT_FIXES_DIR=${exported}`])],
                              ['cmake', '--build', fixing, ...built],
                              ['cmake', '-E', 'make_directory', exported],
                              ['clang-apply-replacements', '--format', ...Array.fromNullishOr(tidy.find(({ style }) => style !== undefined)?.style).map((style) => `--style=${style}`), '--remove-change-desc-files', exported, ...words],
                          ];
                yield* Effect.forEach(commands, (argv) => spawn(argv, { cwd: join(context.root, tree), stdout: 'inherit', stderr: 'inherit' }), { discard: true });
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
