import { join, posix, resolve } from 'node:path';
import { platform } from 'node:process';
import { executor } from '@rasm/nx/executor';
import { MsbuildAnalyzer } from '@rasm/nx/msbuild-analyzer';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Formatter, Option, Order, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

import { restore } from '#/restore';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStrings = Schema.decodeUnknownOption(Schema.Array(Schema.String));
const normalizePathKey = (at: string) => (platform === 'win32' ? at.toLowerCase() : at);
const readLines = (text: string) => Array.dedupe(Iterator.from(String.linesIterator(text)).filter((line) => String.isNonEmpty(line.trim())));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const format = executor.batch(
    Schema.Struct({
        project: Schema.NonEmptyString.annotate({ description: 'Project file, relative to the workspace root' }),
        sources: Schema.Array(Schema.NonEmptyString).annotate({ description: 'Folders and files the project compiles, relative to the workspace root, as the load holds every project it references' }),
        nested: Schema.Array(Schema.NonEmptyString).annotate({ description: 'Folders of referenced projects inside its own, relative to the workspace root' }),
        command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Arguments of dotnet before the subject it formats' }),
        env: executor.env,
    }).annotate({ description: 'Runs dotnet format over the batched projects of one command and every target framework of theirs in one workspace load, failing the projects its findings name' }),
    (tasks, context) =>
        Stream.fromIterable(
            Record.values(
                Array.groupBy(tasks, ({ options: { command, env = {}, __unparsed__ }, project }) => {
                    const [verb, first] = command;
                    const subcommand = first ?? __unparsed__[0];
                    const analyzers = verb === 'format' && subcommand !== 'whitespace' && subcommand !== 'analyzers' ? Option.getOrElse(decodeStrings(project.data.metadata?.['compilerDependencies']), Array.empty<string>).toSorted(Order.String) : [];
                    return Formatter.formatJson({ command, env: Array.sortWith(Record.toEntries(env), ([key]) => key, Order.String), __unparsed__, analyzers });
                }),
            ),
        ).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (group) {
                    const { root } = context;
                    yield* restore(context, group);
                    const fs = yield* FileSystem.FileSystem;
                    const { command, env, __unparsed__ } = Array.headNonEmpty(group).options;
                    const directory = yield* fs.makeTempDirectoryScoped();
                    const solution = join(directory, 'batch.slnx');
                    const projects = Array.map(group, ({ id, options }) => {
                        const file = resolve(root, options.project);
                        return { id, file, key: normalizePathKey(file) };
                    });
                    yield* Stream.fromIterable(Xml.toEvents({ name: 'Solution', attributes: {}, children: projects.map(({ file }) => ({ name: 'Project', attributes: { Path: file }, children: [] })) })).pipe(
                        Stream.pipeThroughChannel(Xml.encodeString()),
                        Stream.mkString,
                        Effect.flatMap((text) => fs.writeFileString(solution, text)),
                    );
                    const nested = Array.difference(
                        group.flatMap(({ options }) => options.nested),
                        group.map(({ options }) => `${posix.dirname(options.project)}/`),
                    );
                    const sources = Array.dedupe(group.flatMap(({ options }) => options.sources));
                    const scoped = __unparsed__.some((word) => word === '--include' || word.startsWith('--include='));
                    const scope = scoped ? [] : [...(sources.length > 0 ? ['--include', ...sources] : []), ...(nested.length > 0 ? ['--exclude', ...nested] : [])];
                    const verifying = [...command, ...__unparsed__].includes('--verify-no-changes');
                    const ran = yield* run(['dotnet', ...command, solution, '--no-restore', ...scope, ...__unparsed__], { cwd: root, env: { ...MsbuildAnalyzer.environment, ...env, TMPDIR: directory } }).pipe(
                        Effect.map(({ stdout, stderr }) => ({ outcome: 'ok' as const, stdout, stderr, message: '' })),
                        Effect.catchTag('ExitError', ({ reason, stdout, stderr, message }) => Effect.succeed({ outcome: verifying && reason._tag === 'Exited' && reason.code === 2 ? ('findings' as const) : ('failure' as const), stdout, stderr, message })),
                    );
                    const stdoutLines = readLines(ran.stdout);
                    const stderrLines = readLines(ran.stderr);
                    const fullOutput = [...stdoutLines, ...stderrLines].join('\n') || ran.message;
                    const projectKeys = new Set(projects.map(Struct.get('key')));
                    const partition = (lines: readonly string[]) =>
                        Array.partition(lines, (line) => {
                            const trimmed = line.trimEnd();
                            const open = trimmed.endsWith(']') ? trimmed.lastIndexOf(' [') : -1;
                            const key = open === -1 ? undefined : normalizePathKey(trimmed.slice(open + 2, -1));
                            return key !== undefined && projectKeys.has(key) ? Result.succeed({ key, line }) : Result.fail(line);
                        });
                    const [attributedStdout, unattributedStdout] = partition(stdoutLines);
                    const [attributedStderr, unattributedStderr] = partition(stderrLines);
                    const ownStdout = Map.groupBy(attributedStdout, Struct.get('key'));
                    const ownStderr = Map.groupBy(attributedStderr, Struct.get('key'));
                    const isolated = ran.outcome === 'findings' && attributedStderr.length > 0 && unattributedStderr.length === 0;
                    return projects.map(({ id, key }) => {
                        const ownIssues = (ownStderr.get(key) ?? []).map(Struct.get('line'));
                        const ownInfo = (ownStdout.get(key) ?? []).map(Struct.get('line'));
                        const taskOutput = [...unattributedStdout, ...ownInfo, ...unattributedStderr, ...ownIssues].join('\n');
                        const success = ran.outcome === 'ok' ? !verifying || ownIssues.length === 0 : isolated && ownIssues.length === 0;
                        return { task: id, result: ran.outcome === 'failure' ? { success: false, terminalOutput: fullOutput } : { success, terminalOutput: success || String.isNonEmpty(taskOutput) ? taskOutput : fullOutput } };
                    });
                }, Effect.scoped),
            ),
            Stream.flattenIterable,
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { format };
