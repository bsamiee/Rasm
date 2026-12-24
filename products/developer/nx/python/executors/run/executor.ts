import { availableParallelism, devNull } from 'node:os';
import { delimiter, join, posix, resolve } from 'node:path';
import process from 'node:process';
import { parseArgs, stripVTControlCharacters } from 'node:util';
import { normalizePath } from '@nx/devkit';
import type { BatchExecutorTaskResult } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { Runtime } from '@rasm/nx/runtime';
import { run as start } from '@rasm/process/child/run';
import { Array, Clock, Effect, Formatter, Number, Option, Order, Predicate, Record, Schema, Semaphore, Stream, String, Struct } from 'effect';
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
        const check = Effect.fnUntraced(function* (group: Array.NonEmptyReadonlyArray<(typeof tasks)[number]>) {
            const [head] = group;
            const { cwd, command, env, source: _, base: __, __unparsed__: words, ...selected } = head.options;
            const uv = Environment.run(selected, cwd, { ...process.env, ...env });
            const program = Array.headNonEmpty(command);
            const directory = resolve(root, cwd);
            const bases = Array.dedupe(group.flatMap(({ options }) => Array.fromNullishOr(options.base)).map((at) => resolve(directory, at)));
            const { values } = parseArgs({ args: [...command, ...words], options: { 'cache-dir': { type: 'string' }, output: { type: 'string', short: 'O' } }, strict: false });
            const structured = group.length > 1 && program === 'mypy' && values.output === undefined;
            const permits = Number.clamp(Math.round(taskGraph?.tasks[head.id]?.weight ?? head.project.data.targets?.[head.target]?.weight ?? 1), { minimum: 1, maximum: cores });
            yield* program === 'mypy' && Predicate.isString(values['cache-dir']) && values['cache-dir'] !== devNull ? Runtime.hold(join(resolve(directory, values['cache-dir']), '.lock')) : Effect.void;
            yield* Effect.acquireRelease(workers.take(permits), () => workers.release(permits));
            const startTime = yield* Clock.currentTimeMillis;
            const { stdout, stderr, reason, message } = yield* start([...uv.command, ...command, ...(structured ? ['-O', 'json'] : []), ...group.flatMap(({ options }) => Array.fromNullishOr(options.source)), ...words], {
                cwd: directory,
                env: { ...env, ...uv.env, ...(bases.length > 0 && { MYPYPATH: [...bases, process.env['MYPYPATH'] ?? ''].filter(String.isNonEmpty).join(delimiter) }) },
                extendEnv: true,
                stdout: stdio,
                stderr: stdio,
            }).pipe(
                Effect.map((ended) => ({ ...ended, reason: undefined, message: '' })),
                Effect.catchTag('ExitError', Effect.succeed),
            );
            const endTime = yield* Clock.currentTimeMillis;
            const printed = stripVTControlCharacters(stdout);
            const warned = stripVTControlCharacters(stderr);
            const nested = Array.sortWith(group, ({ options: { source } }) => source?.length ?? -1, Order.flip(Order.Number));
            const locate = (file: string) =>
                Array.findFirst(nested, ({ options: { source } }) => source !== undefined && (file === source || file.startsWith(`${source}/`))).pipe(Option.map(({ id, project, options: { source = '' } }) => ({ owner: id, path: posix.join('.', posix.relative(cwd, project.data.root), file.slice(source.length)) })));
            const records = structured
                ? [
                      ...printed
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
                      ...warned
                          .split('\n')
                          .filter(String.isNonEmpty)
                          .map((text) => ({ owner: '', text, error: true })),
                  ]
                : Array.mapAccum(`${printed}${warned}`.split('\n'), group.length === 1 ? head.id : '', (held, line) => {
                      const [file = ''] = line.split(':', 1);
                      const { owner, text } = Option.match(locate(file), { onNone: () => ({ owner: group.length === 1 || /^\s/v.test(line) ? held : '', text: line }), onSome: ({ owner: id, path }) => ({ owner: id, text: `${path}${line.slice(file.length)}` }) });
                      return [owner, { owner, text, error: owner !== '' }] as const;
                  })[1];
            const failing = new Set(records.filter(Struct.get('error')).map(Struct.get('owner')));
            const attributed = failing.size > 0 && !failing.has('');
            const finished = reason?._tag === 'Exited' && reason.code === 1 && (program !== 'refurb' || !records.some(({ text }) => /:\d+: error: /v.test(text)));
            return group.map(({ id }): BatchExecutorTaskResult => {
                const own = records.flatMap(({ owner, text }) => (owner === id ? [text] : [])).join('\n');
                const failed = reason !== undefined && (!attributed || failing.has(id));
                const success = reason === undefined || (finished && !failed);
                return { task: id, result: { success, ...(!success && !failed && { status: 'skipped' }), terminalOutput: failed && String.isEmpty(own.trim()) ? `${printed}${warned}${message}\n` : own, startTime, endTime } };
            });
        }, Effect.scoped);
        const grouped = <A extends (typeof tasks)[number]>(members: readonly A[], key: (task: A) => unknown) => Record.values(Array.groupBy(members, (task) => Formatter.formatJson(key(task))));
        const locationOf = ({ options }: (typeof tasks)[number]) => Environment.location(options, { ...process.env, ...options.env });
        return Stream.fromIterable(grouped(tasks, (task) => ({ ...Struct.pick(task.options, ['project', 'selection', 'locked']), folder: locationOf(task) }))).pipe(
            Stream.flatMap(
                (members) =>
                    Effect.gen(function* () {
                        const startTime = yield* Clock.currentTimeMillis;
                        const [{ options }] = members;
                        return yield* Environment.sync(options, { root, stdio, ...Struct.pick(options, ['env']) }).pipe(
                            Effect.as(Stream.fromIterable(grouped(members, (task) => Struct.omit(task.options, ['source', 'base']))).pipe(Stream.mapEffect(check, { concurrency: 'unbounded', unordered: true }), Stream.flattenIterable)),
                            Effect.catchTag('ExitError', ({ stdout, stderr, message }) =>
                                Effect.map(Clock.currentTimeMillis, (endTime) => {
                                    const said = stripVTControlCharacters(`${stdout}${stderr}`);
                                    return Stream.fromIterable(members.map(({ id }): BatchExecutorTaskResult => ({ task: id, result: { success: false, terminalOutput: String.isEmpty(said.trim()) ? `${message}\n` : said, startTime, endTime } })));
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

export { run };
