import { executor, spawned, Words } from '@rasm/nx/runtime';
import { Array, Effect, FileSystem, Option, Path, Schema } from 'effect';
import { queried, replied, Timeout } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXES = 'clang-tidy-fixes';

// --- [MODELS] --------------------------------------------------------------------------

const Cmake = Schema.Struct({
    tree: Schema.String.annotate({ description: 'Folder holding the presets file, relative to the workspace root, where cmake and cpack run' }),
    configure: Schema.String.annotate({ description: 'Configure preset writing the tree, run first where its binary folder holds no CMakeCache.txt' }),
    build: Schema.optionalKey(Schema.String).annotate({ description: 'Build preset cmake --build runs under, the binary folder alone where absent' }),
    folder: Schema.String.annotate({ description: 'Binary folder the configure preset writes, relative to the workspace root' }),
    targets: Schema.Array(Schema.String).annotate({ description: 'Targets cmake --build builds, none where the project imports the packages its configure installs and builds nothing' }),
    outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: "Artifacts the targets write, or the configure installs for a project building nothing, which the target's outputs name through {options.outputs.<n>}" }),
    package: Schema.optionalKey(
        Schema.Struct({
            preset: Schema.String.annotate({ description: 'Package preset cpack runs under' }),
            config: Schema.String.annotate({ description: 'CPackConfig.cmake of the project, relative to the workspace root, whose folder holds the staging tree' }),
            archives: Schema.String.annotate({ description: 'Folder the archives go to, relative to the workspace root, emptied before cpack runs' }),
        }),
    ).annotate({ description: 'Packs the built project with cpack' }),
    fixes: Schema.optionalKey(
        Schema.Struct({
            variables: Schema.NonEmptyArray(Schema.String).annotate({ description: 'CMAKE_<LANG>_CLANG_TIDY cache variables of the tree, each holding the clang-tidy command its language compiles under' }),
            style: Schema.optionalKey(Schema.String).annotate({ description: 'Style clang-apply-replacements formats changed lines in, its file default where absent' }),
        }),
    ).annotate({ description: `Builds the targets in a tree of their own under ${FIXES} of the binary folder, its launchers taking findings as warnings and exporting fixes through CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR, then applies the fixes with clang-apply-replacements --format` }),
    __unparsed__: Words,
}).annotate({
    title: 'Cmake',
    description: `Builds targets of a CMake tree with cmake --build, configuring the tree first where its binary folder holds no CMakeCache.txt, then packs the project with cpack under a package preset, or builds them in a tree of its own under ${FIXES} with clang-tidy fixes exported and applies those fixes with clang-apply-replacements, words after -- reaching the last command`,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Cmake, function* ({ tree, configure, build, folder, targets, package: packed, fixes, __unparsed__: words = [] }, context) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const [cwd, binary] = [path.join(context.root, tree), path.join(context.root, folder)];
    const ran = (argv: Array.NonEmptyReadonlyArray<string>, last: boolean) => spawned(Array.appendAll(argv, last ? words : []), { cwd, stdout: 'inherit', stderr: 'inherit' });
    const configured = Effect.when(
        ran(['cmake', '--preset', configure], false),
        Effect.map(fs.exists(path.join(binary, 'CMakeCache.txt')), (held) => !held),
    );
    yield* Option.match(Option.fromUndefinedOr(fixes), {
        onNone: Effect.fnUntraced(function* () {
            yield* configured;
            yield* Array.match(targets, { onEmpty: () => Effect.void, onNonEmpty: (named) => Effect.asVoid(ran(['cmake', '--build', ...(build === undefined ? [binary] : ['--preset', build]), '--target', ...named], packed === undefined)) });
            yield* Option.match(Option.fromUndefinedOr(packed), {
                onNone: () => Effect.void,
                onSome: ({ preset, config, archives }) =>
                    Effect.andThen(
                        fs.remove(path.join(context.root, archives), { recursive: true, force: true }),
                        ran(['cpack', '--preset', preset, '--config', path.join(context.root, config), '-B', path.dirname(path.join(context.root, config)), '-D', `CPACK_OUTPUT_FILE_PREFIX=${path.join(context.root, archives)}`], true),
                    ),
            });
        }),
        onSome: Effect.fnUntraced(function* ({ variables, style }) {
            const [fixing, exported] = [path.join(binary, FIXES), path.join(binary, FIXES, 'fixes')];
            const [queries, seconds] = yield* Effect.all([queried(context.root), Timeout]);
            const { cache } = yield* replied(cwd, configure, queries, seconds);
            const launchers = cache.entries.filter(({ name }) => variables.includes(name));
            yield* ran(['cmake', '--preset', configure, '-B', fixing, ...launchers.flatMap(({ name, value }) => [`-D${name}=${value};--warnings-as-errors=-*`, `-D${name}_EXPORT_FIXES_DIR=${exported}`])], false);
            yield* ran(['cmake', '--build', fixing, '--target', ...targets], false);
            yield* fs.makeDirectory(exported, { recursive: true });
            yield* ran(['clang-apply-replacements', '--format', ...Array.fromNullishOr(style).map((held) => `--style=${held}`), '--remove-change-desc-files', exported], true);
        }),
    });
    return { success: true };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Cmake, execute };
