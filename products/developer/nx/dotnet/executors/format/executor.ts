import { executor, spawn } from '@rasm/nx/runtime';
import { Array, Config, Effect, FileSystem, Option, Path, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray).annotate({ description: 'Arguments of dotnet per command, a failed one stopping no other' }),
        project: Schema.String.annotate({ description: 'Project file, relative to the workspace root' }),
        frameworks: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({
            description: 'Target frameworks each command runs once for, dotnet format analyzing the first alone without them',
        }),
    }).annotate({
        description: 'Runs dotnet format commands on a project',
    }),
    function* ({ commands, project, frameworks = [], __unparsed__: words }, { root }) {
        const [path, fs, cache] = yield* Effect.all([Path.Path, FileSystem.FileSystem, Config.option(Config.String('CACHE_DIR'))]);
        const env = Option.match(cache, { onNone: () => ({}), onSome: (folder) => ({ TMPDIR: path.join(folder, 'dotnet-format') }) });
        yield* Effect.forEach(Object.values(env), (folder) => fs.makeDirectory(folder, { recursive: true }), { discard: true });
        const selections = frameworks.length === 0 ? [[]] : frameworks.map((framework) => ['--framework', framework]);
        yield* Effect.validate(Array.cartesian(commands, selections), ([command, selection]) => spawn(['dotnet', ...command, project, ...selection, ...words], { cwd: root, env }), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
