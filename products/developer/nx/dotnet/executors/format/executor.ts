import { join, posix, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Formatter, Record, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const format = executor.batch(
    Schema.Struct({
        project: Schema.NonEmptyString.annotate({ description: 'Project file, relative to the workspace root' }),
        sources: Schema.Array(Schema.NonEmptyString).annotate({ description: 'Folders and files the project compiles, relative to the workspace root, as the load holds every project it references' }),
        nested: Schema.Array(Schema.NonEmptyString).annotate({ description: 'Folders of referenced projects inside its own, relative to the workspace root' }),
        command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Arguments of dotnet before the subject it formats' }),
        env: executor.env,
    }).annotate({ description: 'Runs dotnet format over the batched projects of one command and every target framework of theirs in one workspace load, failing the projects its findings name' }),
    (tasks, { root }) =>
        Stream.fromIterable(Record.values(Array.groupBy(tasks, ({ options }) => Formatter.formatJson(Struct.omit(options, ['project', 'sources', 'nested']))))).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (group) {
                    const fs = yield* FileSystem.FileSystem;
                    const { command, env, __unparsed__ } = Array.headNonEmpty(group).options;
                    const directory = yield* fs.makeTempDirectoryScoped();
                    const solution = join(directory, 'batch.slnx');
                    const projects = Array.map(group, ({ id, options }) => ({ id, file: resolve(root, options.project) }));
                    yield* Stream.fromIterable(Xml.toEvents({ name: 'Solution', attributes: {}, children: projects.map(({ file }) => ({ name: 'Project', attributes: { Path: file }, children: [] })) })).pipe(
                        Stream.pipeThroughChannel(Xml.encodeString()),
                        Stream.mkString,
                        Effect.flatMap((text) => fs.writeFileString(solution, text)),
                    );
                    const nested = Array.difference(
                        group.flatMap(({ options }) => options.nested),
                        group.map(({ options }) => `${posix.dirname(options.project)}/`),
                    );
                    const scope = __unparsed__.includes('--include') ? [] : ['--include', ...Array.dedupe(group.flatMap(({ options }) => options.sources)), ...(nested.length > 0 ? ['--exclude', ...nested] : [])];
                    const { success, output } = yield* run(['dotnet', ...command, solution, '--no-restore', ...scope, ...__unparsed__], { cwd: root, env: { ...env, TMPDIR: directory } }).pipe(
                        Effect.map(({ stdout, stderr }) => ({ success: true, output: `${stdout}${stderr}` })),
                        Effect.catchTag('ExitError', ({ stdout, stderr, message }) => Effect.succeed({ success: false, output: `${stdout}${stderr}` || message })),
                    );
                    const lines = Array.dedupe(Array.fromIterable(String.linesIterator(output)));
                    const findings = projects.map(({ id, file }) => ({ id, own: lines.filter((line) => line.endsWith(`[${file}]`)) }));
                    const attributed = findings.some(({ own }) => own.length > 0);
                    return findings.map(({ id, own }) => ({ task: id, result: { success: success || (attributed && own.length === 0), terminalOutput: success || attributed ? own.join('\n') : output } }));
                }, Effect.scoped),
            ),
            Stream.flattenIterable,
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { format };
