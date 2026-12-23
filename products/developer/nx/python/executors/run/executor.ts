import { availableParallelism } from 'node:os';
import { delimiter, posix, resolve } from 'node:path';
import process from 'node:process';
import { stripVTControlCharacters } from 'node:util';
import type { BatchExecutorTaskResult } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { run as start } from '@rasm/process/child/run';
import { Array, Clock, Effect, Formatter, Option, Schema, Stream, String, Struct } from 'effect';
import { Environment } from '#/environment';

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
    (tasks, { root, projectName }) =>
        Stream.fromIterable(Map.groupBy(tasks, ({ options }) => Formatter.formatJson(Struct.omit(options, ['source', 'base']))).values()).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (group) {
                    const { cwd, command, env, __unparsed__: words, ...selected } = (yield* Effect.fromOption(Array.head(group))).options;
                    const uv = Environment.run(selected, cwd);
                    const bases = group.flatMap(({ options }) => Array.fromNullishOr(options.base)).map((at) => resolve(root, cwd, at));
                    const stdio = projectName === undefined ? 'pipe' : 'inherit';
                    const startTime = yield* Clock.currentTimeMillis;
                    const { stdout, stderr, reason, message } = yield* start([...uv.command, ...command, ...group.flatMap(({ options }) => Array.fromNullishOr(options.source)), ...words], {
                        cwd: resolve(root, cwd),
                        env: { ...env, ...uv.env, ...(bases.length > 0 && { MYPYPATH: [...bases, process.env['MYPYPATH'] ?? ''].filter(String.isNonEmpty).join(delimiter) }) },
                        extendEnv: true,
                        stdout: stdio,
                        stderr: stdio,
                    }).pipe(
                        Effect.map((ended) => ({ ...ended, reason: undefined, message: '' })),
                        Effect.catchTag('ExitError', Effect.succeed),
                    );
                    const endTime = yield* Clock.currentTimeMillis;
                    const said = stripVTControlCharacters(`${stdout}${stderr}`);
                    const [, lines] = Array.mapAccum(said.split('\n'), Option.none<string>(), (held, line) => {
                        const owner = Array.findFirst(group, ({ options: { source } }) => group.length === 1 || (source !== undefined && line.startsWith(`${source}/`))).pipe(Option.map(Struct.get('id')));
                        const reached = /^\s/v.test(line) ? held : owner;
                        return [reached, { line, owner: Option.getOrElse(reached, () => '') }] as const;
                    });
                    const owned = Map.groupBy(lines, Struct.get('owner'));
                    const named = group.some(({ id }) => owned.has(id));
                    const halted = Array.headNonEmpty(command) === 'refurb' && lines.some(({ line }) => /:\d+: error: /v.test(line));
                    const finished = reason?._tag === 'Exited' && reason.code === 1 && !halted;
                    return group.map(({ id, project, options: { source } }): BatchExecutorTaskResult => {
                        const at = posix.relative(cwd, project.data.root);
                        const own = (owned.get(id) ?? []).map(({ line }) => (source !== undefined && line.startsWith(`${source}/`) ? line.replace(source, () => at) : line)).join('\n');
                        const failed = reason !== undefined && (!named || owned.has(id));
                        const success = reason === undefined || (finished && !failed);
                        return { task: id, result: { success, ...(!success && !failed && { status: 'skipped' }), terminalOutput: failed && String.isEmpty(own.trim()) ? `${said}${message}\n` : own, startTime, endTime } };
                    });
                }),
                { concurrency: availableParallelism(), unordered: true },
            ),
            Stream.flattenIterable,
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
