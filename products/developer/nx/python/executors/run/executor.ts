import { availableParallelism, devNull } from 'node:os';
import { delimiter, join, posix, resolve } from 'node:path';
import process from 'node:process';
import { stripVTControlCharacters } from 'node:util';
import { normalizePath } from '@nx/devkit';
import type { BatchExecutorTaskResult } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { Runtime } from '@rasm/nx/runtime';
import { run as start } from '@rasm/process/child/run';
import { Array, Clock, Effect, Formatter, Number, Option, Order, Result, Schema, Semaphore, Stream, String, Struct, UndefinedOr } from 'effect';
import { Environment } from '#/environment';

// --- [VALUES] --------------------------------------------------------------------------

const MYPY_NOTE = /^[^\n:]+: note: /v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMypyDiagnostic = Schema.decodeUnknownOption(Schema.Struct({ file: Schema.String, line: Schema.Finite, column: Schema.Finite, message: Schema.String, hint: Schema.NullOr(Schema.String), code: Schema.NullOr(Schema.String), severity: Schema.String }).pipe(Schema.fromJsonString));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const run = executor.batch(
    Schema.Struct({
        ...Environment.fields,
        cwd: executor.cwd,
        command: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'Program and arguments. Tasks of a batch that differ in source alone share one process' }),
        source: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Folder the program checks for this project, relative to cwd, passed after the arguments' }),
        base: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Folder other projects import source from, relative to cwd, added to MYPYPATH' }),
        env: executor.env,
    }).annotate({ description: 'Runs a program in an environment uv installs from the lock, checking the projects of a batch in one process and giving each its own findings' }),
    (tasks, { root, projectName, taskGraph }) => {
        const stdio = projectName === undefined ? 'pipe' : 'inherit';
        const cores = availableParallelism();
        const workers = Semaphore.makeUnsafe(cores);
        const [persistent, isolated] = Array.partition(tasks, (task) => UndefinedOr.match(Environment.location(task.options, { ...process.env, ...task.options.env }), { onUndefined: () => Result.fail(task), onDefined: (folder) => Result.succeed({ task, folder }) }));
        const syncGroups = [...Map.groupBy(persistent, ({ task: { options }, folder }) => Formatter.formatJson({ project: options.project, selection: options.selection, folder })).values()];
        return Stream.unwrap(
            Effect.forEach(
                syncGroups,
                Effect.fnUntraced(function* (entries) {
                    const head = yield* Effect.fromOption(Array.head(entries));
                    const selected = Struct.pick(head.task.options, ['project', 'selection', 'environment', 'compiled']);
                    const sync = Effect.fnUntraced(function* (locked: boolean) {
                        const startTime = yield* Clock.currentTimeMillis;
                        const failure = yield* Environment.sync({ ...selected, locked }, { root, stdio, ...Struct.pick(head.task.options, ['env']) }).pipe(
                            Effect.as(Option.none<string>()),
                            Effect.catchTag('ExitError', ({ stdout, stderr, message }) => {
                                const said = stripVTControlCharacters(`${stdout}${stderr}`);
                                return Effect.succeedSome(String.isEmpty(said.trim()) ? `${message}\n` : said);
                            }),
                        );
                        const endTime = yield* Clock.currentTimeMillis;
                        return { failure, startTime, endTime };
                    });
                    const fail = (group: readonly (typeof entries)[number][], outcome: { readonly failure: Option.Option<string>; readonly startTime: number; readonly endTime: number } | undefined): readonly BatchExecutorTaskResult[] =>
                        outcome === undefined ? [] : Option.match(outcome.failure, { onNone: Array.empty<BatchExecutorTaskResult>, onSome: (terminalOutput) => group.map(({ task: { id } }) => ({ task: id, result: { success: false, terminalOutput, startTime: outcome.startTime, endTime: outcome.endTime } })) });
                    const [lockedEntries, frozenEntries] = Array.partition(entries, (entry) => (entry.task.options.locked ? Result.succeed(entry) : Result.fail(entry)));
                    const primary = Array.isReadonlyArrayNonEmpty(lockedEntries) ? yield* sync(true) : undefined;
                    const fallback = Array.isReadonlyArrayNonEmpty(frozenEntries) && (primary === undefined || Option.isSome(primary.failure)) ? yield* sync(false) : undefined;
                    const lockedReady = primary !== undefined && Option.isNone(primary.failure) ? lockedEntries : [];
                    const frozenReady = Array.isReadonlyArrayNonEmpty(frozenEntries) && Option.isNone(fallback?.failure ?? primary?.failure ?? Option.none()) ? frozenEntries : [];
                    return { ready: [...lockedReady, ...frozenReady].map(Struct.get('task')), failures: [...fail(lockedEntries, primary), ...fail(frozenEntries, fallback)] };
                }),
                { concurrency: 'unbounded' },
            ).pipe(
                Effect.map((synced) => {
                    const ready = [...isolated, ...synced.flatMap(Struct.get('ready'))];
                    const groups = [...Map.groupBy(ready, ({ options }) => Formatter.formatJson(Struct.omit(options, ['source', 'base']))).values()];
                    return Stream.concat(
                        Stream.fromIterable(synced.flatMap(Struct.get('failures'))),
                        Stream.fromIterable(groups).pipe(
                            Stream.mapEffect(
                                Effect.fnUntraced(function* (group) {
                                    const head = yield* Effect.fromOption(Array.head(group));
                                    const { cwd, command, env, __unparsed__: words, ...selected } = head.options;
                                    const uv = Environment.run(selected, cwd, { ...process.env, ...env });
                                    const program = Array.headNonEmpty(command);
                                    const cwdPath = resolve(root, cwd);
                                    const bases = Array.dedupe(group.flatMap(({ options }) => Array.fromNullishOr(options.base)).map((at) => resolve(cwdPath, at)));
                                    const passed = [...command, ...words];
                                    const cacheLock =
                                        program === 'mypy'
                                            ? Array.findLast(passed, (word, index) => (word.startsWith('--cache-dir=') ? Option.some(word.slice('--cache-dir='.length)) : Option.liftPredicate(word, () => passed[index - 1] === '--cache-dir'))).pipe(
                                                  Option.filter((dir) => dir !== devNull && String.isNonEmpty(dir)),
                                                  Option.map((dir) => join(resolve(cwdPath, dir), '.lock')),
                                                  Option.getOrUndefined,
                                              )
                                            : undefined;
                                    const jsonMypy = group.length > 1 && program === 'mypy' && !words.some((word) => word === '--output' || word.startsWith('--output=') || word.startsWith('-O'));
                                    const permits = Number.clamp(Math.round(taskGraph?.tasks[head.id]?.weight ?? head.project.data.targets?.[head.target]?.weight ?? 1), { minimum: 1, maximum: cores });
                                    const runProcess = Effect.gen(function* () {
                                        const startTime = yield* Clock.currentTimeMillis;
                                        const outcome = yield* start([...uv.command, ...command, ...(jsonMypy ? ['-O', 'json'] : []), ...group.flatMap(({ options }) => Array.fromNullishOr(options.source)), ...words], {
                                            cwd: cwdPath,
                                            env: { ...env, ...uv.env, ...(bases.length > 0 && { MYPYPATH: [...bases, process.env['MYPYPATH'] ?? ''].filter(String.isNonEmpty).join(delimiter) }) },
                                            extendEnv: true,
                                            stdout: stdio,
                                            stderr: stdio,
                                        }).pipe(
                                            Effect.map((ended) => ({ ...ended, reason: undefined, message: '' })),
                                            Effect.catchTag('ExitError', Effect.succeed),
                                        );
                                        const endTime = yield* Clock.currentTimeMillis;
                                        return { ...outcome, startTime, endTime };
                                    }).pipe(workers.withPermits(permits));
                                    const { stdout, stderr, reason, message, startTime, endTime } = yield* cacheLock === undefined ? runProcess : Effect.scoped(Runtime.hold(cacheLock).pipe(Effect.andThen(runProcess)));
                                    const outText = stripVTControlCharacters(stdout);
                                    const errText = stripVTControlCharacters(stderr);
                                    const said = `${outText}${errText}`;
                                    const bySource = Array.sortWith(group, ({ options: { source } }) => source?.length ?? -1, Order.flip(Order.Number));
                                    const textLines = jsonMypy
                                        ? Array.empty<{ readonly line: string; readonly owner: string }>()
                                        : Array.mapAccum(said.split('\n'), Option.none<string>(), (held, line) => {
                                              const owner = Array.findFirst(bySource, ({ options: { source } }) => group.length === 1 || (source !== undefined && (line.startsWith(`${source}/`) || line.startsWith(`${source}:`)))).pipe(Option.map(Struct.get('id')));
                                              const reached = /^\s/v.test(line) ? held : owner;
                                              return [reached, { line, owner: Option.getOrElse(reached, () => '') }] as const;
                                          })[1];
                                    const byId = new Map(group.map((task) => [task.id, task] as const));
                                    const records = jsonMypy
                                        ? [
                                              ...outText
                                                  .split('\n')
                                                  .filter(String.isNonEmpty)
                                                  .map((line) =>
                                                      Option.match(decodeMypyDiagnostic(line), {
                                                          onNone: () => {
                                                              const note = MYPY_NOTE.test(line);
                                                              return { owner: '', text: line, error: !note, unownedError: !note };
                                                          },
                                                          onSome: (diagnostic) => {
                                                              const file = normalizePath(diagnostic.file);
                                                              const matched = Array.findFirst(bySource, ({ options: { source } }) => source !== undefined && (file === source || file.startsWith(`${source}/`)));
                                                              return Option.match(matched, {
                                                                  onNone: () => ({ owner: '', text: line, error: diagnostic.severity === 'error', unownedError: diagnostic.severity === 'error' }),
                                                                  onSome: ({ id, project, options: { source } }) => {
                                                                      const at = posix.normalize(posix.relative(cwd, project.data.root));
                                                                      const path = UndefinedOr.match(source, { onUndefined: () => file, onDefined: (prefix) => (file === prefix ? at : posix.join(at, file.slice(prefix.length + 1))) });
                                                                      const location = [path, ...Array.takeWhile([diagnostic.line, diagnostic.column], (position) => position > 0)].join(':');
                                                                      const header = `${location}: ${diagnostic.severity}: ${diagnostic.message}${diagnostic.code === null ? '' : ` [${diagnostic.code}]`}`;
                                                                      return { owner: id, text: diagnostic.hint === null ? header : `${header}\n${diagnostic.hint}`, error: diagnostic.severity === 'error', unownedError: false };
                                                                  },
                                                              });
                                                          },
                                                      }),
                                                  ),
                                              ...errText
                                                  .split('\n')
                                                  .filter(String.isNonEmpty)
                                                  .map((line) => ({ owner: '', text: line, error: true, unownedError: true })),
                                          ]
                                        : textLines.map(({ line, owner }) => {
                                              const task = byId.get(owner);
                                              const source = task?.options.source;
                                              const at = task === undefined ? '' : posix.normalize(posix.relative(cwd, task.project.data.root));
                                              return { owner, text: source !== undefined && line.startsWith(`${source}/`) ? posix.join(at, line.slice(source.length + 1)) : line, error: owner !== '', unownedError: false };
                                          });
                                    const halted = !jsonMypy && program === 'refurb' && textLines.some(({ line }) => /:\d+: error: /v.test(line));
                                    const owned = Map.groupBy(records, Struct.get('owner'));
                                    const failedIds = new Set(records.filter(({ owner, error }) => owner !== '' && error).map(Struct.get('owner')));
                                    const named = !records.some(Struct.get('unownedError')) && failedIds.size > 0;
                                    const finished = reason?._tag === 'Exited' && reason.code === 1 && !halted;
                                    return group.map(({ id }): BatchExecutorTaskResult => {
                                        const own = (owned.get(id) ?? []).map(Struct.get('text')).join('\n');
                                        const failed = reason !== undefined && (!named || failedIds.has(id));
                                        const success = reason === undefined || (finished && !failed);
                                        return { task: id, result: { success, ...(!success && !failed && { status: 'skipped' }), terminalOutput: failed && String.isEmpty(own.trim()) ? `${said}${message}\n` : own, startTime, endTime } };
                                    });
                                }),
                                { concurrency: 'unbounded', unordered: true },
                            ),
                            Stream.flattenIterable,
                        ),
                    );
                }),
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
