import { executor, Folder, located, spawned, Words } from '@rasm/nx/runtime';
import { Array, Console, Effect, FileSystem, Option, Path, Schema, String } from 'effect';
import { CommandLine } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FRAMEWORK_FLAG = /^(?:--framework(?:[=:]|$)|-f)/u;

// --- [MODELS] --------------------------------------------------------------------------

class Format extends Schema.Opaque<Format>()(
    Schema.Struct({
        commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray).annotate({ description: 'dotnet format subcommands and switches, in run order' }),
        project: Schema.String.annotate({ description: 'Project file to format' }),
        frameworks: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Target frameworks evaluated by MSBuild for a multi-targeted project' }),
        temporary: Schema.optionalKey(Folder).annotate({ description: "Folder the commands take as TMPDIR, which .NET's Path.GetTempPath reads on Unix and where Roslyn's MSBuild build host leaves the socket of its named pipe" }),
        __unparsed__: Words,
    }).annotate({ title: 'Format', description: 'Runs dotnet format on one project across its target frameworks without formatting referenced projects' }),
) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Format, function* ({ commands, project, frameworks = [], temporary, __unparsed__: words = [] }, { root }) {
    const [path, fs] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const tmpdir = Option.flatten(yield* Effect.transposeOption(Option.map(Option.fromUndefinedOr(temporary), located)));
    yield* Effect.forEach(Option.toArray(tmpdir), (folder) => fs.makeDirectory(folder, { recursive: true }), { discard: true });
    const target = path.resolve(root, project);
    const env = Option.match(tmpdir, { onNone: () => ({}), onSome: (TMPDIR) => ({ TMPDIR }) });
    const invocations = commands.flatMap((command) => {
        const selected = [...command, ...words].some((word) => FRAMEWORK_FLAG.test(word)) ? [] : frameworks;
        return Array.match(selected, {
            onEmpty: () => [['dotnet', ...command, target, ...words] as const],
            onNonEmpty: (targets) => targets.map((framework) => ['dotnet', ...command, target, '--framework', framework, ...words] as const),
        });
    });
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
