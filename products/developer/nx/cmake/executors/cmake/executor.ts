import { join } from 'node:path';
import { executor, spawn } from '@rasm/nx/runtime';
import { Effect, Schema } from 'effect';
import { configure } from '#/file-api';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        configure: Schema.String.annotate({ description: 'Configure preset run first' }),
        build: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey).annotate({ description: 'cmake --build preset or folder for the targets of the project, which build nowhere without it' }),
        commands: Schema.NonEmptyArray(Schema.String).pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Argument lists run in order after the build' }),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Paths the target outputs name as {options.outputs.<n>}' }),
    }).annotate({
        description: 'Configures a CMake tree with cmake --preset, then builds the targets of the project there and runs its commands, words after -- reaching the last one',
    }),
    function* ({ tree, configure: preset, build, commands = [], __unparsed__: words }, context) {
        const { targets } = yield* configure(context, tree, preset, build === undefined && commands.length === 0 ? words : []);
        const steps = [...(build === undefined ? [] : [['cmake', '--build', ...build, '--target', ...(yield* targets)] as const]), ...commands];
        yield* Effect.forEach(steps, (argv, index) => spawn([...argv, ...(index === steps.length - 1 ? words : [])], { cwd: join(context.root, tree), stdout: 'inherit', stderr: 'inherit' }), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
