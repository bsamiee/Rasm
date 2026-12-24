import { join, posix, resolve } from 'node:path';
import { platform } from 'node:process';
import { executor } from '@rasm/nx/executor';
import { MsbuildAnalyzer } from '@rasm/nx/msbuild-analyzer';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Formatter, Option, Order, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

import { restore } from '#/restore';

// --- [TYPES] ---------------------------------------------------------------------------

const FormatReport = Schema.Struct({ FilePath: Schema.String, FileChanges: Schema.Array(Schema.Struct({ LineNumber: Schema.Int, CharNumber: Schema.Int, FormatDescription: Schema.String })) }).pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStrings = Schema.decodeUnknownOption(Schema.Array(Schema.String));
const normalizePathKey = (at: string) => (platform === 'win32' ? at.toLowerCase() : at);
const readLines = (text: string) => Array.dedupe(Iterator.from(String.linesIterator(text)).filter((line) => String.isNonEmpty(line.trim())));
const inside = (dir: string, at: string) => NxWorkspace.isContained(posix.relative(dir, at));
const ownsSource = (sources: readonly string[], nested: readonly string[], rel: string) => sources.some((src) => (src.endsWith('/') ? inside(src, rel) : rel === src)) && !nested.some((dir) => inside(dir, rel) && !sources.includes(rel));
const formatReportLines = ({ FilePath, FileChanges }: (typeof FormatReport.Type)[number]) => FileChanges.map(({ LineNumber, CharNumber, FormatDescription }) => `${FilePath}(${LineNumber},${CharNumber}): ${FormatDescription}`);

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
                        return { id, file, key: normalizePathKey(file), sources: options.sources, nested: options.nested };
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
                    const allSources = Array.dedupe(group.flatMap(({ options }) => options.sources));
                    const [directories, files] = Array.partition(allSources, (at) => (at.endsWith('/') ? Result.succeed(at) : Result.fail(at)));
                    const sources = [...directories, ...files.filter((at) => !directories.some((dir) => inside(dir, at)) || nested.some((dir) => inside(dir, at)))];
                    const scoped = __unparsed__.some((word) => word === '--include' || word.startsWith('--include='));
                    const scope = scoped ? [] : [...(sources.length > 0 ? ['--include', ...sources] : []), ...(nested.length > 0 ? ['--exclude', ...nested] : [])];
                    const verifying = [...command, ...__unparsed__].includes('--verify-no-changes');
                    const reportPath = verifying && !__unparsed__.some((word) => word === '--report' || word.startsWith('--report=')) ? join(directory, 'report.json') : undefined;
                    const ran = yield* run(['dotnet', ...command, solution, '--no-restore', ...scope, ...(reportPath === undefined ? [] : ['--report', reportPath]), ...__unparsed__], { cwd: root, env: { ...MsbuildAnalyzer.environment, ...env, TMPDIR: directory } }).pipe(
                        Effect.map(({ stdout, stderr }) => ({ outcome: 'ok' as const, stdout, stderr, message: '' })),
                        Effect.catchTag('ExitError', ({ reason, stdout, stderr, message }) => Effect.succeed({ outcome: verifying && reason._tag === 'Exited' && reason.code === 2 ? ('findings' as const) : ('failure' as const), stdout, stderr, message })),
                    );
                    const reported = (reportPath === undefined ? Array.empty<(typeof FormatReport.Type)[number]>() : Option.getOrElse(yield* NxWorkspace.decodeOptionalFile(FormatReport, reportPath), Array.empty)).filter(({ FileChanges }) => FileChanges.length > 0);
                    const stdoutLines = readLines(ran.stdout);
                    const stderrLines = readLines(ran.stderr);
                    const reportedText = reported.flatMap(formatReportLines);
                    const fullOutput = [...stdoutLines, ...stderrLines, ...(stderrLines.length === 0 ? reportedText : [])].join('\n') || ran.message;
                    const projectKeys = new Set(projects.map(Struct.get('key')));
                    const partition = (lines: readonly string[]) =>
                        Array.partition(lines, (line) => {
                            const trimmed = line.trimEnd();
                            const open = trimmed.endsWith(']') ? trimmed.lastIndexOf(' [') : -1;
                            const raw = open === -1 ? undefined : trimmed.slice(open + 2, -1);
                            const key = raw === undefined ? undefined : normalizePathKey(raw.split('::')[0] ?? raw);
                            return key !== undefined && projectKeys.has(key) ? Result.succeed({ key, line }) : Result.fail(line);
                        });
                    const [attributedStdout, unattributedStdout] = partition(stdoutLines);
                    const [attributedStderr, unattributedStderr] = partition(stderrLines);
                    const ownStdout = Map.groupBy(attributedStdout, Struct.get('key'));
                    const ownStderr = Map.groupBy(attributedStderr, Struct.get('key'));
                    const reportedByFile = reported.map((entry) => ({ rel: NxWorkspace.relativize(root, entry.FilePath), normalized: normalizePathKey(resolve(root, entry.FilePath)), lines: formatReportLines(entry) }));
                    const unownedReports = reportedByFile.filter(({ rel, normalized }) => !projects.some(({ sources: ownSources, nested: ownNested }) => ownsSource(ownSources, ownNested, rel)) && !attributedStderr.some(({ line }) => normalizePathKey(line).includes(normalized)));
                    const single = projects.length === 1;
                    const isolated = ran.outcome === 'findings' && unattributedStderr.length === 0 && unownedReports.length === 0 && (attributedStderr.length > 0 || reported.length > 0);
                    return projects.map(({ id, key, sources: ownSources, nested: ownNested }) => {
                        const ownIssues = (ownStderr.get(key) ?? []).map(Struct.get('line'));
                        const ownReported = Array.dedupe(reportedByFile.filter(({ rel }) => ownsSource(ownSources, ownNested, rel)).flatMap(Struct.get('lines')));
                        const issues = ownIssues.length > 0 ? ownIssues : ownReported;
                        const ownInfo = (ownStdout.get(key) ?? []).map(Struct.get('line'));
                        const taskOutput = [...unattributedStdout, ...ownInfo, ...unattributedStderr, ...issues].join('\n');
                        const clean = single ? ownIssues.length === 0 && reported.length === 0 : issues.length === 0 && unownedReports.length === 0;
                        const success = ran.outcome === 'ok' ? !verifying || clean : !single && isolated && clean;
                        return { task: id, result: ran.outcome === 'failure' ? { success: false, terminalOutput: fullOutput } : { success, terminalOutput: success || String.isNonEmpty(taskOutput) ? taskOutput : fullOutput } };
                    });
                }, Effect.scoped),
            ),
            Stream.flattenIterable,
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { format };
