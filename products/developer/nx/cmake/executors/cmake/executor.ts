import { join } from 'node:path';
import { executor, spawn, UnparsedArguments } from '@rasm/nx/runtime';
import { Effect, Schema } from 'effect';
import { configure } from '#/file-api';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder holding the presets file, relative to the workspace root, where cmake and every command run' }),
        configure: Schema.String.annotate({ description: 'Configure preset cmake --preset runs before every other command, recording the tree it writes for the graph' }),
        build: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey).annotate({ description: "Build preset or folder under which cmake --build builds the targets that the File API reply of the run's configure lists for the project's source folder, absent for a vcpkg port the configure installs" }),
        commands: Schema.NonEmptyArray(Schema.String).pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Commands run in turn after the build, as argument vectors: ctest over the tests of the project, cmake --install of its build, or cpack of its install tree' }),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: "Artifacts the targets write, the files vcpkg lists for a port the configure installs, or the folder cpack writes to, which the target's outputs name through {options.outputs.<n>}" }),
        __unparsed__: UnparsedArguments,
    }).annotate({
        title: 'Cmake',
        description: "Configures a CMake tree with cmake --preset and records it for the graph, then builds targets there with cmake --build and runs the project's tests, install, or packaging commands, words after -- reaching the last command",
    }),
    function* ({ tree, configure: preset, build, commands = [], __unparsed__: words }, context) {
        const { targets } = yield* configure(context, tree, preset, build === undefined && commands.length === 0 ? words : []);
        const steps = [...(build === undefined ? [] : [['cmake', '--build', ...build, '--target', ...(yield* targets)] as const]), ...commands];
        yield* Effect.forEach(steps, (argv, index) => spawn([...argv, ...(index === steps.length - 1 ? words : [])], { cwd: join(context.root, tree), stdout: 'inherit', stderr: 'inherit' }), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
