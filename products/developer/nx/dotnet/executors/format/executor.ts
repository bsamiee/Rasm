import type { TaskResult } from '@nx/devkit/internal';
import { inside } from '@rasm/nx/inference';
import { batched, executor, Folder, located, spawned, Words } from '@rasm/nx/runtime';
import { Array, Clock, Console, Effect, FileSystem, flow, Option, Order, Path, Record, Schema, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { CommandLine } from 'effect/process';
import { grouped } from '#/executors/build/executor';

// --- [TYPES] ---------------------------------------------------------------------------

type Planned = readonly [string, Format];

// --- [MODELS] --------------------------------------------------------------------------

class Format extends Schema.Opaque<Format>()(
    Schema.Struct({
        commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray).annotate({ description: 'dotnet format subcommands and their switches, run in order, which the plugin infers' }),
        project: Schema.String.annotate({ description: 'Project file the commands run on' }),
        temporary: Schema.optionalKey(Folder).annotate({ description: "Folder the commands take as TMPDIR, which .NET's Path.GetTempPath reads on Unix and where Roslyn's MSBuild build host leaves the socket of its named pipe" }),
        __unparsed__: Words,
    }).annotate({ title: 'Format', description: 'Runs dotnet format commands in order on one project, or once each over a solution of every batched project, formatting the files of those projects alone' }),
) {}
const Report = Schema.Struct({ FilePath: Schema.String }).pipe(Schema.Array, Schema.fromJsonString).annotate({ description: 'The file dotnet format --report writes, one entry per document it changed or would change' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatted = Effect.fnUntraced(function* (root: string, group: Array.NonEmptyReadonlyArray<Planned>) {
    const [path, fs] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const [, { commands, temporary, __unparsed__: words = [] }] = Array.headNonEmpty(group);
    const tmpdir = Option.flatten(yield* Effect.transposeOption(Option.map(Option.fromUndefinedOr(temporary), located)));
    yield* Effect.forEach(Option.toArray(tmpdir), (folder) => fs.makeDirectory(folder, { recursive: true }), { discard: true });
    const members = Array.map(group, ([task, { project }]) => ({ task, project: path.resolve(root, project), folder: path.dirname(path.resolve(root, project)) }));
    const nested = Array.sortWith(members, (member) => member.folder.length, Order.flip(Order.Number));
    const owner = ({ FilePath }: { readonly FilePath: string }) => Array.findFirst(nested, (member) => inside(member.folder)(FilePath));
    const [startTime, folder] = yield* Effect.all([Clock.currentTimeMillis, fs.makeTempDirectoryScoped()]);
    const target = group.length === 1 ? Array.headNonEmpty(members).project : path.join(folder, 'batch.slnx');
    yield* group.length === 1 ? Effect.void : Stream.fromIterable(Xml.toEvents({ name: 'Solution', attributes: {}, children: members.map(({ project }) => ({ name: 'Project', attributes: { Path: project }, children: [] })) })).pipe(Stream.pipeThroughChannel(Xml.encode()), Stream.run(fs.sink(target)));
    const runs = yield* Effect.forEach(
        commands,
        Effect.fnUntraced(function* (command, index) {
            const report = path.join(folder, `${index}.json`);
            const argv = ['dotnet', ...command, target, '--include', ...members.map((member) => path.relative(root, member.folder) || '.'), '--report', report, ...words] as const;
            const { stdout, stderr, code } = yield* spawned(argv, { cwd: root, env: Option.match(tmpdir, { onNone: () => ({}), onSome: (TMPDIR) => ({ TMPDIR }) }) }).pipe(
                Effect.map((printed) => ({ stdout: printed, stderr: '', code: 0 })),
                Effect.catchReason('NxError', 'Exited', (exited) => Effect.succeed(exited)),
            );
            const invoked = CommandLine.display(argv);
            const changed = yield* Effect.option(Effect.flatMap(fs.readFileString(report), Schema.decodeEffect(Report)));
            const owners = changed.pipe(
                Option.filter(() => code === 2),
                Option.flatMap(flow(Array.map(owner), Option.all)),
            );
            const blamed = code === 0 ? Option.some(new Set<string>()) : Option.map(owners, (found) => new Set(found.map(Struct.get('task'))));
            return { command: invoked, lines: [stdout, stderr].join('').split('\n'), blamed };
        }),
    );
    const endTime = yield* Clock.currentTimeMillis;
    const said = (project: string, { command, lines }: (typeof runs)[number]) => {
        const own = lines.filter((text) => text.endsWith(`[${project}]`));
        return [command, ...(own.length > 0 ? own : lines)];
    };
    return Array.map(members, ({ task, project }) => {
        const failed = runs.filter(({ blamed }) => Option.match(blamed, { onNone: () => true, onSome: (tasks) => tasks.has(task) }));
        const result: TaskResult = { success: failed.length === 0, terminalOutput: failed.flatMap((each) => said(project, each)).join('\n'), startTime, endTime };
        return { task, result };
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Format, function* (format, context) {
    const [{ result }] = yield* formatted(context.root, [[context.root, format]]);
    yield* Console.log(result.terminalOutput);
    return { success: result.success };
});

const batch = batched(Format, (_, inputs, context) => Stream.flattenIterable(Stream.mapEffect(Stream.fromIterable(grouped(Record.toEntries(inputs))), (group) => Effect.scoped(formatted(context.root, group)))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { batch, execute, Format };
