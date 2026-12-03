import { executor, Folder, located, spawned, Words } from '@rasm/nx/runtime';
import { Array, Console, Effect, FileSystem, Option, Path, Schema, String } from 'effect';
import { CommandLine } from 'effect/process';

// --- [MODELS] --------------------------------------------------------------------------

class Format extends Schema.Opaque<Format>()(
    Schema.Struct({
        commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray).annotate({ description: 'dotnet format subcommands and their switches, run in order, which the plugin infers' }),
        project: Schema.String.annotate({ description: 'Project file the commands run on' }),
        frameworks: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({
            description: 'Target frameworks each command runs once for with --framework, inferred for a multi-targeted project, which dotnet format otherwise analyzes for its first target framework alone',
        }),
        temporary: Schema.optionalKey(Folder).annotate({ description: "Folder the commands take as TMPDIR, which .NET's Path.GetTempPath reads on Unix and where Roslyn's MSBuild build host leaves the socket of its named pipe" }),
        __unparsed__: Words,
    }).annotate({ title: 'Format', description: 'Runs dotnet format commands in order on one project, once per target framework the options name, formatting the files of that project alone, linked files included' }),
) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Format, function* ({ commands, project, frameworks = [], temporary, __unparsed__: words = [] }, { root }) {
    const [path, fs] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const tmpdir = Option.flatten(yield* Effect.transposeOption(Option.map(Option.fromUndefinedOr(temporary), located)));
    yield* Effect.forEach(Option.toArray(tmpdir), (folder) => fs.makeDirectory(folder, { recursive: true }), { discard: true });
    const env = Option.match(tmpdir, { onNone: () => ({}), onSome: (TMPDIR) => ({ TMPDIR }) });
    const selected = Array.match(frameworks, { onEmpty: () => [[]], onNonEmpty: (named) => named.map((framework) => ['--framework', framework]) });
    const invocations = Array.cartesianWith(commands, selected, (command, selection) => ['dotnet', ...command, path.resolve(root, project), ...selection, ...words] as const);
    const results = yield* Effect.forEach(invocations, (argv) =>
        spawned(argv, { cwd: root, env }).pipe(
            Effect.as(true),
            Effect.catchReason('NxError', 'Exited', ({ stdout, stderr }) => Console.log([CommandLine.display(argv), stdout, stderr].filter(String.isNonEmpty).join('\n')).pipe(Effect.as(false))),
        ),
    );
    return { success: results.every(Boolean) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Format };
