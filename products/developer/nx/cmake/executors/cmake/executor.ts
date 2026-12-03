import { executor, spawned, Words } from '@rasm/nx/runtime';
import { Array, Effect, FileSystem, Path, Predicate, Schema } from 'effect';
import { configure, targeted } from '#/workspace';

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
    __unparsed__: Words,
}).annotate({
    title: 'Cmake',
    description: "Configures a CMake tree with cmake --preset and records it for the graph, then builds targets there with cmake --build, runs the project's tests with ctest, installs it with cmake --install, or packs it with cpack under a package preset, words after -- reaching the last command",
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Cmake, function* ({ tree, configure: preset, build, test, install, package: packed, __unparsed__: words }, context) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const cwd = path.join(context.root, tree);
    const ran = (argv: Array.NonEmptyReadonlyArray<string>, last: boolean) => spawned(Array.appendAll(argv, last ? words : []), { cwd, stdout: 'inherit', stderr: 'inherit' });
    yield* Effect.forEach(Array.fromNullishOr(packed), ({ archives }) => fs.remove(path.join(context.root, archives), { recursive: true, force: true }), { discard: true });
    const folder = yield* configure(context.root, tree, preset, [build, test, install, packed].every(Predicate.isUndefined) ? words : []);
    const targets = build === undefined ? [] : yield* targeted(context.root, folder, context.project.data.root);
    const steps: readonly Array.NonEmptyReadonlyArray<string>[] = [
        ...Array.match(targets, { onEmpty: () => [], onNonEmpty: (named) => [['cmake', '--build', ...(build?.preset === undefined ? [folder] : ['--preset', build.preset]), '--target', ...named] as const] }),
        ...Array.fromNullishOr(test).map(({ preset: tested, directory }) => ['ctest', '--preset', tested, '--test-dir', path.join(context.root, directory)] as const),
        ...Array.fromNullishOr(install).map(({ directory }) => ['cmake', '--install', path.join(context.root, directory)] as const),
        ...Array.fromNullishOr(packed).map(({ preset: named, config, archives }) => ['cpack', '--preset', named, '--config', path.join(context.root, config), '-B', path.dirname(path.join(context.root, config)), '-D', `CPACK_OUTPUT_FILE_PREFIX=${path.join(context.root, archives)}`] as const),
    ];
    yield* Effect.forEach(steps, (argv, index) => ran(argv, index === steps.length - 1), { discard: true });
    return { success: true };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Cmake, execute };
