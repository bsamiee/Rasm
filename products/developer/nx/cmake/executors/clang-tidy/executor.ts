import { join } from 'node:path';
import { executor, spawn, UnparsedArguments } from '@rasm/nx/runtime';
import { Array, Effect, Schema } from 'effect';
import { configure } from '#/file-api';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder holding the presets file, relative to the workspace root, where cmake runs' }),
        presets: Schema.NonEmptyArray(
            Schema.Struct({
                configure: Schema.String.annotate({ description: 'Configure preset cmake --preset runs, whose CMAKE_<LANG>_CLANG_TIDY launchers the compiles run' }),
                build: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Build preset or folder cmake --build runs under' }),
            }),
        ).annotate({ description: 'Presets the targets build under in turn, a failed one stopping no later one' }),
        fixes: Schema.optionalKey(Schema.Literal(true)).annotate({
            description: 'Builds in a tree of its own under clang-tidy-fixes of each build folder, its launchers taking findings as warnings and exporting fixes through CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR, and applies the fixes with clang-apply-replacements --format before the next preset builds',
        }),
        __unparsed__: UnparsedArguments,
    }).annotate({
        title: 'ClangTidy',
        description:
            "Configures a CMake tree under each configure preset that sets CMAKE_<LANG>_CLANG_TIDY with cmake --preset and records it for the graph, then builds the targets that the File API reply lists for the project's source folder there with cmake --build, whose compiles report clang-tidy findings, or builds them in a tree of its own under clang-tidy-fixes with fixes exported and applies those fixes with clang-apply-replacements, words after -- reaching the last command of each preset",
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
