import { executor, spawned, Words } from '@rasm/nx/runtime';
import { Array, Config, Console, Effect, FileSystem, Option, Path, Schema, String } from 'effect';
import { CommandLine } from 'effect/process';
import plugin from '#/package.json' with { type: 'json' };

// --- [MODELS] --------------------------------------------------------------------------

class Format extends Schema.Opaque<Format>()(
    Schema.Struct({
        commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray).annotate({ description: 'dotnet format subcommands and their switches, run in order, which the plugin infers' }),
        project: Schema.String.annotate({ description: 'Project file the commands run on' }),
        frameworks: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({
            description: 'Target frameworks each command runs once for with --framework, inferred for a multi-targeted project, which dotnet format otherwise analyzes for its first target framework alone',
        }),
        __unparsed__: Words,
    }).annotate({
        title: 'Format',
        description:
            'Runs dotnet format commands in order on one project, once per target framework the options name, formatting the files of that project alone, linked files included, under a TMPDIR in CACHE_DIR where that is set, as .NET reads TMPDIR on Unix and the MSBuild build host of Roslyn leaves the socket of its named pipe there',
    }),
) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Format, function* ({ commands, project, frameworks = [], __unparsed__: words }, { root }) {
    const [path, fs, cache] = yield* Effect.all([Path.Path, FileSystem.FileSystem, Config.option(Config.String('CACHE_DIR'))]);
    const tmpdir = Option.map(cache, (folder) => path.join(folder, plugin.name));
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
