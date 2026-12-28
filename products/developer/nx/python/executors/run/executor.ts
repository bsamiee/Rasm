import { devNull } from 'node:os';
import { delimiter, join, posix, resolve } from 'node:path';
import process from 'node:process';
import { parseArgs, stripVTControlCharacters } from 'node:util';
import { normalizePath } from '@nx/devkit';
import type { BatchExecutorTaskResult } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Clock, Effect, Formatter, Number, Option, Order, Predicate, Record, Schema, Semaphore, Stream, String, Struct } from 'effect';
import { UvEnvironment } from '#/uv-environment';

// --- [VALUES] --------------------------------------------------------------------------

const MYPY_NOTE = /^[^\n:]+: note: /v;
const CHECKERS: Record.ReadonlyRecord<string, { readonly jsonArgs?: readonly string[]; readonly locksCache?: boolean; readonly syntaxError?: RegExp }> = { mypy: { jsonArgs: ['-O', 'json'], locksCache: true }, refurb: { syntaxError: /:\d+: error: /v } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMypyDiagnostic = Schema.decodeUnknownOption(Schema.Struct({ file: Schema.String, line: Schema.Finite, column: Schema.Finite, message: Schema.String, hint: Schema.NullOr(Schema.String), code: Schema.NullOr(Schema.String), severity: Schema.String }).pipe(Schema.fromJsonString));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
            const { cwd, command, env, links = {}, __unparsed__: words } = head.options;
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
            const { values } = parseArgs({ args: [...command, ...words], options: { 'cache-dir': { type: 'string' }, output: { type: 'string', short: 'O' } }, strict: false });
            const structured = group.length > 1 && jsonArgs.length > 0 && values.output === undefined;
            const permits = Number.clamp(Math.round(taskGraph?.tasks[head.id]?.weight ?? head.project.data.targets?.[head.target]?.weight ?? 1), { minimum: 1, maximum: parallel });
            yield* locksCache && Predicate.isString(values['cache-dir']) && values['cache-dir'] !== devNull ? NxRuntime.lock(join(resolve(directory, values['cache-dir']), '.lock')) : Effect.void;
            yield* Semaphore.takeScoped(workers, permits);
            const startTime = yield* Clock.currentTimeMillis;
            const { stdout, stderr, reason, message } = yield* runProcess([...uv.command, ...command, ...(structured ? jsonArgs : []), ...group.flatMap(({ options }) => Array.fromNullishOr(options.source)), ...words], {
                cwd: directory,
                env: { ...env, ...uv.env, ...(bases.length > 0 && { MYPYPATH: [...bases, process.env['MYPYPATH'] ?? ''].filter(String.isNonEmpty).join(delimiter) }) },
                extendEnv: true,
                stdout: channel,
                stderr: channel,
            }).pipe(
                Effect.map((output) => ({ stdout: output.stdout, stderr: output.stderr, reason: undefined, message: '' })),
                Effect.catchTag('ProcessError', Effect.succeed),
            );
            const endTime = yield* Clock.currentTimeMillis;
            const outputText = readable(stdout);
            const errorText = readable(stderr);
            const deepestFirst = Array.sortWith(group, ({ options: { source } }) => source?.length ?? -1, Order.flip(Order.Number));
            const locate = (file: string) =>
                Array.findFirst(deepestFirst, ({ options: { source } }) => source !== undefined && (file === source || file.startsWith(`${source}/`))).pipe(
                    Option.map(({ id, project, options: { source = '' } }) => ({ owner: id, path: posix.join('.', posix.relative(cwd, project.data.root), file.slice(source.length)) })),
                );
            const records = structured
                ? [
                      ...outputText
                          .split('\n')
                          .filter(String.isNonEmpty)
                          .map((line) =>
                              Option.match(decodeMypyDiagnostic(line), {
                                  onNone: () => ({ owner: '', text: line, error: !MYPY_NOTE.test(line) }),
                                  onSome: ({ file, line: row, column, severity, message: said, code, hint }) =>
                                      Option.match(locate(normalizePath(file)), {
                                          onNone: () => ({ owner: '', text: line, error: severity === 'error' }),
                                          onSome: ({ owner, path }) => ({ owner, text: [`${[path, ...Array.takeWhile([row, column], (position) => position > 0)].join(':')}: ${severity}: ${said}${code === null ? '' : ` [${code}]`}`, ...Array.fromNullishOr(hint)].join('\n'), error: severity === 'error' }),
                                      }),
                              }),
                          ),
                      ...errorText
                          .split('\n')
                          .filter(String.isNonEmpty)
                          .map((text) => ({ owner: '', text, error: true })),
                  ]
                : Array.mapAccum(`${outputText}${errorText}`.split('\n'), group.length === 1 ? head.id : '', (currentOwner, line) => {
                      const [file = ''] = line.split(':', 1);
                      const { owner, text } = Option.match(locate(file), { onNone: () => ({ owner: group.length === 1 || /^\s/v.test(line) ? currentOwner : '', text: line }), onSome: ({ owner: id, path }) => ({ owner: id, text: `${path}${line.slice(file.length)}` }) });
                      return [owner, { owner, text, error: owner !== '' }] as const;
                  })[1];
            const failing = new Set(records.filter(Struct.get('error')).map(Struct.get('owner')));
            const isAttributed = failing.size > 0 && !failing.has('');
            const isCompleted = reason?._tag === 'Exited' && reason.code === 1 && !records.some(({ text }) => syntaxError?.test(text) === true);
            return group.map(({ id }): BatchExecutorTaskResult => {
                const ownText = records.flatMap(({ owner, text }) => (owner === id ? [text] : [])).join('\n');
                const failed = reason !== undefined && (!isAttributed || failing.has(id));
                const success = reason === undefined || (isCompleted && !failed);
                return { task: id, result: { success, ...(!success && !failed && { status: 'skipped' }), terminalOutput: failed && String.isEmpty(ownText.trim()) ? `${outputText}${errorText}${message}\n` : ownText, startTime, endTime } };
            });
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
                                    return Stream.fromIterable(members.map(({ id }): BatchExecutorTaskResult => ({ task: id, result: { success: false, terminalOutput: String.isEmpty(failureText.trim()) ? `${message}\n` : failureText, startTime, endTime } })));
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
