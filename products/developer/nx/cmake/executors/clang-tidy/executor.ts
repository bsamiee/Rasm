import { executor, spawned, Words } from '@rasm/nx/runtime';
import { Array, Effect, Exit, FileSystem, flow, Option, Path, Schema } from 'effect';
import { configure, flag, launched, targeted } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXES = 'clang-tidy-fixes';

// --- [MODELS] --------------------------------------------------------------------------

const Linted = Schema.Struct({
    configure: Schema.String.annotate({ description: 'Configure preset cmake --preset runs, whose CMAKE_<LANG>_CLANG_TIDY launchers the compiles run' }),
    build: Schema.optionalKey(Schema.String).annotate({ description: 'Build preset cmake --build runs under, the build folder of the configure preset alone where absent' }),
});

const ClangTidy = Schema.Struct({
    tree: Schema.String.annotate({ description: 'Folder holding the presets file, relative to the workspace root, where cmake runs' }),
    presets: Schema.NonEmptyArray(Linted).annotate({ description: 'Presets the targets build under in turn, a failed one stopping no later one' }),
    fixes: Schema.optionalKey(Schema.Literal(true)).annotate({
        description: `Builds in a tree of its own under ${FIXES} of each build folder, its launchers taking findings as warnings and exporting fixes through CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR, and applies the fixes with clang-apply-replacements --format before the next preset builds`,
    }),
    __unparsed__: Words,
}).annotate({
    title: 'ClangTidy',
    description: `Configures a CMake tree under each configure preset that sets CMAKE_<LANG>_CLANG_TIDY with cmake --preset and records it for the graph, then builds the targets that the File API reply lists for the project's source folder there with cmake --build, whose compiles report clang-tidy findings, or builds them in a tree of its own under ${FIXES} with fixes exported and applies those fixes with clang-apply-replacements, words after -- reaching the last command of each preset`,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(ClangTidy, function* ({ tree, presets, fixes, __unparsed__: words }, { root, project }) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const ran = (argv: Array.NonEmptyReadonlyArray<string>) => spawned(argv, { cwd: path.join(root, tree), stdout: 'inherit', stderr: 'inherit' });
    const prepared = Effect.fnUntraced(function* (preset: string) {
        const folder = yield* configure(root, tree, preset, []);
        return { folder, targets: yield* targeted(root, folder, project.data.root) };
    });
    const checked = Effect.fnUntraced(function* ({ configure: preset, build }: typeof Linted.Type) {
        const { folder, targets } = yield* prepared(preset);
        yield* ran(['cmake', '--build', ...(build === undefined ? [folder] : ['--preset', build]), '--target', ...targets, ...words]);
    });
    const fixed = Effect.fnUntraced(function* ({ configure: preset }: typeof Linted.Type) {
        const { folder, targets } = yield* prepared(preset);
        const [fixing, exported] = [path.join(folder, FIXES), path.join(folder, FIXES, 'fixes')];
        const launchers = yield* launched(folder);
        yield* ran(['cmake', '--preset', preset, '-B', fixing, ...launchers.flatMap(({ variable, launcher }) => [`-D${variable}=${launcher.join(';')};--warnings-as-errors=-*`, `-D${variable}_EXPORT_FIXES_DIR=${exported}`])]);
        yield* ran(['cmake', '--build', fixing, '--target', ...targets]);
        yield* fs.makeDirectory(exported, { recursive: true });
        yield* ran(['clang-apply-replacements', '--format', ...Option.toArray(Array.findFirst(launchers, ({ launcher }) => flag(launcher, 'format-style'))).map((style) => `--style=${style}`), '--remove-change-desc-files', exported, ...words]);
    });
    yield* Exit.asVoidAll(yield* Effect.forEach(presets, flow(fixes === true ? fixed : checked, Effect.exit)));
    return { success: true };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ClangTidy, execute };
