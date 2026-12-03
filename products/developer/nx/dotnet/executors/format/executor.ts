import { executor, spawn, UnparsedArguments } from '@rasm/nx/runtime';
import { Array, Config, Effect, FileSystem, Option, Path, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray).annotate({ description: 'dotnet format subcommands and their switches, run in order, which the plugin infers' }),
        project: Schema.String.annotate({ description: 'Project file the commands run on' }),
        frameworks: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({
            description: 'Target frameworks each command runs once for with --framework, inferred for a multi-targeted project, which dotnet format otherwise analyzes for its first target framework alone',
        }),
        __unparsed__: UnparsedArguments,
    }).annotate({
        title: 'Format',
        description:
            'Runs dotnet format commands in order on one project, once per target framework the options name, formatting the files of that project alone, linked files included, under a TMPDIR in CACHE_DIR where that is set, as .NET reads TMPDIR on Unix and the MSBuild build host of Roslyn leaves the socket of its named pipe there',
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
