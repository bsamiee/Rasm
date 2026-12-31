import { devNull } from 'node:os';
import { delimiter, join, posix, resolve } from 'node:path';
import process from 'node:process';
import { parseArgs, stripVTControlCharacters } from 'node:util';
import { normalizePath } from '@nx/devkit';
import type { BatchExecutorTaskResult } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ProcessError } from '@rasm/process/errors';
import { runProcess } from '@rasm/process/run';
import { Array, Clock, Effect, Formatter, Function, Number, Option, Order, Predicate, Record, Schema, Semaphore, Stream, String, Struct } from 'effect';
import { UvEnvironment } from '#/uv-environment';

// --- [VALUES] --------------------------------------------------------------------------

const CHECKERS: Record.ReadonlyRecord<string, { readonly jsonArgs?: readonly string[]; readonly locksCache?: boolean; readonly syntaxError?: RegExp }> = { mypy: { jsonArgs: ['-O', 'json'], locksCache: true }, refurb: { syntaxError: /:\d+: error: /v } };
const MYPY_NOTE = /^[^\n:]+: note: /v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMypyDiagnostic = Schema.decodeUnknownOption(Schema.Struct({ file: Schema.String, line: Schema.Finite, column: Schema.Finite, message: Schema.String, hint: Schema.NullOr(Schema.String), code: Schema.NullOr(Schema.String), severity: Schema.String }).pipe(Schema.fromJsonString));

// --- [COMPOSITION] ---------------------------------------------------------------------

const runExecutor = executor.batch(
    Schema.Struct({
        ...UvEnvironment.fields,
        cwd: executor.cwd,
        command: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'Program and arguments. Tasks of a batch that differ in source alone share one process' }),
        source: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Folder the program checks for this project, relative to cwd, passed after the arguments' }),
        base: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Folder other projects import source from, relative to cwd, added to MYPYPATH' }),
        links: Schema.optionalKey(Schema.Record(Schema.String, Schema.NonEmptyString)).annotate({ description: 'Folders the command names by a link, each with the folder its findings are printed under, relative to cwd' }),
        env: executor.env,
    }).annotate({ description: 'Runs a program in an environment uv installs from the lock, checking the projects of a batch in one process and giving each its own findings' }),
    (tasks, { root, projectName, taskGraph, parallel }) => {
        const stdio = projectName === undefined ? 'pipe' : 'inherit';
        const workers = Semaphore.makeUnsafe(parallel);
        const check = Effect.fnUntraced(function* (group: Array.NonEmptyReadonlyArray<(typeof tasks)[number]>) {
            const [head] = group;
            const { cwd, command, env, links = {}, __unparsed__ } = head.options;
            const uv = UvEnvironment.runCommand(head.options, cwd, env);
            const { jsonArgs = [], locksCache = false, syntaxError } = CHECKERS[Array.headNonEmpty(command)] ?? {};
            const directory = resolve(root, cwd);
            const shownFolders = Record.toEntries(links).flatMap(([link, folder]) => {
                const shown = NxWorkspace.isContained(folder) ? folder : resolve(directory, folder);
                return [resolve(directory, link), link].map((path) => [`${path}/`, `${shown}/`] as const);
            });
            const readable = (output: string) => shownFolders.reduce((text, [link, folder]) => text.replaceAll(link, () => folder), stripVTControlCharacters(output));
            const channel = shownFolders.length > 0 ? 'pipe' : stdio;
            const bases = Array.dedupe(group.flatMap(({ options }) => Array.fromNullishOr(options.base)).map((base) => resolve(directory, base)));
            const { values } = parseArgs({ args: [...command, ...__unparsed__], options: { 'cache-dir': { type: 'string' }, output: { type: 'string', short: 'O' } }, strict: false });
            const single = group.length === 1;
            const structured = !single && jsonArgs.length > 0 && values.output === undefined;
            const permits = Number.clamp(Math.round(taskGraph?.tasks[head.id]?.weight ?? head.project.data.targets?.[head.target]?.weight ?? 1), { minimum: 1, maximum: parallel });
            yield* locksCache && Predicate.isString(values['cache-dir']) && values['cache-dir'] !== devNull ? NxRuntime.lock(join(resolve(directory, values['cache-dir']), '.lock')) : Effect.void;
            yield* Semaphore.takeScoped(workers, permits);
            const startTime = yield* Clock.currentTimeMillis;
            const execution = yield* runProcess([...uv.command, ...command, ...(structured ? jsonArgs : []), ...group.flatMap(({ options }) => Array.fromNullishOr(options.source)), ...__unparsed__], {
                cwd: directory,
                env: { ...env, ...uv.env, ...(bases.length > 0 && { MYPYPATH: [...bases, process.env['MYPYPATH'] ?? ''].filter(String.isNonEmpty).join(delimiter) }) },
                accepts: Function.constTrue,
                stdout: channel,
                stderr: channel,
            });
            const endTime = yield* Clock.currentTimeMillis;
            const { stdout, stderr } = execution;
            const outputText = readable(stdout);
            const errorText = readable(stderr);
            const deepestFirst = Array.sortWith(group, ({ options: { source } }) => source?.length ?? -1, Order.flip(Order.Number));
            const locate = (file: string) =>
                Array.findFirst(deepestFirst, ({ options: { source } }) => source !== undefined && (file === source || file.startsWith(`${source}/`))).pipe(
                    Option.map(({ id, project, options: { source = '' } }) => ({ owner: id, path: posix.join('.', posix.relative(cwd, project.data.root), file.slice(source.length)) })),
                );
            const records = structured
                ? [
                      ...Array.filter(String.linesIterator(outputText), String.isNonEmpty).map((text) =>
                          Option.match(decodeMypyDiagnostic(text), {
                              onNone: () => ({ owner: '', text, error: !MYPY_NOTE.test(text) }),
                              onSome: ({ file, line, column, severity, message, code, hint }) =>
                                  Option.match(locate(normalizePath(file)), {
                                      onNone: () => ({ owner: '', text, error: severity === 'error' }),
                                      onSome: ({ owner, path }) => ({ owner, text: [`${[path, ...Array.takeWhile([line, column], (position) => position > 0)].join(':')}: ${severity}: ${message}${code === null ? '' : ` [${code}]`}`, ...Array.fromNullishOr(hint)].join('\n'), error: severity === 'error' }),
                                  }),
                          }),
                      ),
                      ...Array.filter(String.linesIterator(errorText), String.isNonEmpty).map((text) => ({ owner: '', text, error: true })),
                  ]
                : (single ? [`${outputText}${errorText}`] : [outputText, errorText]).flatMap(
                      (stream) =>
                          Array.mapAccum(stream.split('\n'), single ? head.id : '', (currentOwner, line) => {
                              const [file = ''] = line.split(':', 1);
                              const record = Option.match(locate(file), { onNone: () => ({ owner: single || /^\s/v.test(line) ? currentOwner : '', text: line }), onSome: ({ owner, path }) => ({ owner, text: `${path}${line.slice(file.length)}` }) });
                              return [record.owner, { ...record, error: record.owner !== '' }] as const;
                          })[1],
                  );
            const findings = Map.groupBy(records, Struct.get('owner'));
            const failing = new Set(records.filter(Struct.get('error')).map(Struct.get('owner')));
            const isAttributed = failing.size > 0 && !failing.has('');
            const passed = execution.hasExitCode(0);
            const isCompleted = execution.hasExitCode(1) && !records.some(({ text }) => syntaxError?.test(text) === true);
            const results = group.map(({ id }) => {
                const ownText = (findings.get(id) ?? []).map(Struct.get('text')).join('\n');
                const failed = !passed && (!isAttributed || failing.has(id));
                const success = passed || (isCompleted && !failed);
                return { task: id, success, skipped: !success && !failed, output: failed && !String.hasNonWhitespace(ownText) ? undefined : ownText };
            });
            const fallback = results.some(({ output }) => output === undefined) ? `${outputText}${errorText}${ProcessError.format(execution.status, execution.subject, { stdout, stderr })}\n` : '';
            return results.map(({ task, success, skipped, output = fallback }): BatchExecutorTaskResult => ({ task, result: { success, ...(skipped && { status: 'skipped' }), terminalOutput: output, startTime, endTime } }));
        }, Effect.scoped);
        const grouped = <A extends (typeof tasks)[number]>(members: readonly A[], key: (task: A) => unknown) => Record.values(Array.groupBy(members, (task) => Formatter.formatJson(key(task))));
        return Stream.fromIterable(grouped(tasks, (task) => ({ ...Struct.pick(task.options, ['project', 'selection', 'locked']), folder: UvEnvironment.path(task.options, task.options.env) }))).pipe(
            Stream.flatMap(
                (members) =>
                    Effect.gen(function* () {
                        const startTime = yield* Clock.currentTimeMillis;
                        const [{ options }] = members;
                        return yield* UvEnvironment.sync(options, { root, stdio, ...Struct.pick(options, ['env']) }).pipe(
                            Effect.as(Stream.fromIterable(grouped(members, (task) => Struct.omit(task.options, ['source', 'base']))).pipe(Stream.mapEffect(check, { concurrency: 'unbounded', unordered: true }), Stream.flattenIterable)),
                            Effect.catchTag('ProcessError', ({ stdout, stderr, message }) =>
                                Effect.map(Clock.currentTimeMillis, (endTime) => {
                                    const failureText = stripVTControlCharacters(`${stdout}${stderr}`);
                                    const terminalOutput = String.hasNonWhitespace(failureText) ? failureText : `${message}\n`;
                                    return Stream.fromIterable(members.map(({ id }): BatchExecutorTaskResult => ({ task: id, result: { success: false, terminalOutput, startTime, endTime } })));
                                }),
                            ),
                        );
                    }).pipe(Stream.unwrap),
                { concurrency: 'unbounded' },
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runExecutor };
