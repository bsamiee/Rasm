import { executor, spawned, Words } from '@rasm/nx/runtime';
import { Array, Effect, FileSystem, Option, Path, Predicate, Schema } from 'effect';
import { cached, configure, targeted } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXES = 'clang-tidy-fixes';

// --- [MODELS] --------------------------------------------------------------------------

const Cmake = Schema.Struct({
    tree: Schema.String.annotate({ description: 'Folder holding the presets file, relative to the workspace root, where cmake, ctest, and cpack run' }),
    configure: Schema.String.annotate({ description: 'Configure preset cmake --preset runs before every other command, recording the tree it writes for the graph' }),
    build: Schema.optionalKey(
        Schema.Struct({
            preset: Schema.optionalKey(Schema.String).annotate({ description: 'Build preset cmake --build runs under, the build folder of the configure preset alone where absent' }),
        }),
    ).annotate({ description: "Builds with cmake --build the targets that the File API reply of the run's configure lists for the project's source folder, absent for a vcpkg port the configure installs" }),
    outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: "Artifacts the targets write, or the files vcpkg lists for a port the configure installs, which the target's outputs name through {options.outputs.<n>}" }),
    test: Schema.optionalKey(
        Schema.Struct({
            preset: Schema.String.annotate({ description: 'Test preset ctest runs under' }),
            directory: Schema.String.annotate({ description: 'Build folder of the project ctest runs the tests of, relative to the workspace root' }),
        }),
    ).annotate({ description: 'Runs the tests of the project with ctest under a test preset' }),
    install: Schema.optionalKey(
        Schema.Struct({
            directory: Schema.String.annotate({ description: 'Build folder of the project cmake --install installs, relative to the workspace root' }),
        }),
    ).annotate({ description: 'Installs the built project with cmake --install under the install prefix of its configure preset' }),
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
    ).annotate({ description: `Builds the targets in a tree of their own under ${FIXES} of the build folder, its launchers taking findings as warnings and exporting fixes through CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR, then applies the fixes with clang-apply-replacements --format` }),
    __unparsed__: Words,
}).annotate({
    title: 'Cmake',
    description: `Configures a CMake tree with cmake --preset and records it for the graph, then builds targets there with cmake --build, runs the project's tests with ctest, installs it with cmake --install, or packs it with cpack under a package preset, or builds the targets in a tree of its own under ${FIXES} with clang-tidy fixes exported and applies those fixes with clang-apply-replacements, words after -- reaching the last command`,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Cmake, function* ({ tree, configure: preset, build, test, install, package: packed, fixes, __unparsed__: words = [] }, context) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const { root } = (yield* Effect.flatMap(Effect.fromNullishOr(context.projectName), (project) => Effect.fromNullishOr(context.projectGraph.nodes[project]))).data;
    const cwd = path.join(context.root, tree);
    const ran = (argv: Array.NonEmptyReadonlyArray<string>, last: boolean) => spawned(Array.appendAll(argv, last ? words : []), { cwd, stdout: 'inherit', stderr: 'inherit' });
    yield* Effect.forEach(Array.fromNullishOr(packed), ({ archives }) => fs.remove(path.join(context.root, archives), { recursive: true, force: true }), { discard: true });
    const folder = yield* configure(context.root, tree, preset, [build, test, install, packed, fixes].every(Predicate.isUndefined) ? words : []);
    const targets = build === undefined ? [] : yield* targeted(context.root, folder, root);
    const steps: readonly Array.NonEmptyReadonlyArray<string>[] = [
        ...Array.match(targets, { onEmpty: () => [], onNonEmpty: (named) => [['cmake', '--build', ...(build?.preset === undefined ? [folder] : ['--preset', build.preset]), '--target', ...named] as const] }),
        ...Array.fromNullishOr(test).map(({ preset: tested, directory }) => ['ctest', '--preset', tested, '--test-dir', path.join(context.root, directory)] as const),
        ...Array.fromNullishOr(install).map(({ directory }) => ['cmake', '--install', path.join(context.root, directory)] as const),
        ...Array.fromNullishOr(packed).map(({ preset: named, config, archives }) => ['cpack', '--preset', named, '--config', path.join(context.root, config), '-B', path.dirname(path.join(context.root, config)), '-D', `CPACK_OUTPUT_FILE_PREFIX=${path.join(context.root, archives)}`] as const),
    ];
    yield* Option.match(Option.fromUndefinedOr(fixes), {
        onNone: () => Effect.forEach(steps, (argv, index) => ran(argv, index === steps.length - 1), { discard: true }),
        onSome: Effect.fnUntraced(function* ({ variables, style }) {
            const [fixing, exported] = [path.join(folder, FIXES), path.join(folder, FIXES, 'fixes')];
            const launchers = (yield* cached(folder)).filter(({ name }) => variables.includes(name));
            yield* ran(['cmake', '--preset', preset, '-B', fixing, ...launchers.flatMap(({ name, value }) => [`-D${name}=${value};--warnings-as-errors=-*`, `-D${name}_EXPORT_FIXES_DIR=${exported}`])], false);
            yield* Effect.when(ran(['cmake', '--build', fixing, '--target', ...targets], false), Effect.succeed(Array.isReadonlyArrayNonEmpty(targets)));
            yield* fs.makeDirectory(exported, { recursive: true });
            yield* ran(['clang-apply-replacements', '--format', ...Array.fromNullishOr(style).map((held) => `--style=${held}`), '--remove-change-desc-files', exported], true);
        }),
    });
    return { success: true };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Cmake, execute };
