import { hash } from 'node:crypto';
import { dirname, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { createProjectFileMapUsingProjectGraph } from '@nx/devkit';
import type { BatchExecutorTaskResult } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { Traversal } from '@rasm/nx/traversal';
import { Array, Cause, Clock, Console, Effect, Equal, Match, Number, Option, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

const decodeMessage = Schema.decodeOption(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const classifyEvent = Match.type<unknown>().pipe(
    Match.when(Schema.is(Schema.Struct({ reason: Schema.Literal('compiler-message'), manifest_path: Schema.String, message: Schema.Struct({ level: Schema.String, rendered: Schema.NullOr(Schema.String) }) })), ({ manifest_path, message: { level, rendered } }) => ({
        owner: dirname(manifest_path),
        hasFailed: level.startsWith('error'),
        hasCompileFailed: level.startsWith('error'),
        hasWarned: level === 'warning',
        output: Array.fromNullishOr(rendered),
    })),
    Match.when(Schema.is(Schema.Struct({ reason: Schema.Literal('compiler-artifact'), manifest_path: Schema.String, target: Schema.Struct({ kind: Schema.Array(Schema.String) }) })), ({ manifest_path, target: { kind } }) => ({ owner: dirname(manifest_path), isBuilt: !kind.includes('custom-build') })),
    Match.when(Schema.is(Schema.Struct({ reason: Schema.Literal('build-finished'), success: Schema.Literal(false) })), () => ({ hasBuildFailed: true })),
    Match.when(Schema.is(Schema.Struct({ type: Schema.Literal('suite'), event: Schema.Literals(['ok', 'failed']), nextest: Schema.Struct({ crate: Schema.String }) })), ({ event, nextest: { crate } }) => ({ owner: crate, isTested: true, hasFailed: event === 'failed' })),
    Match.when(Schema.is(Schema.Struct({ type: Schema.Literal('test'), event: Schema.Literal('failed'), name: Schema.String, stdout: Schema.optionalKey(Schema.String) })), ({ name, stdout }) => ({ owner: Array.headNonEmpty(String.split(name, '::')), hasFailed: true, output: [`${name}\n${stdout ?? ''}`] })),
    Match.orElse(() => ({})),
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const cargoExecutor = executor.batch(
    Schema.Struct({
        cwd: Schema.String.annotate({ description: 'Cargo workspace root, relative to the Nx workspace root' }),
        commands: Schema.NonEmptyArray(
            Schema.Struct({
                args: Schema.NonEmptyArray(Schema.String),
                passthroughArgs: Schema.String.pipe(Schema.Array, Schema.optionalKey),
                env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
                partition: Schema.optionalKey(Schema.Literals(['count', 'hash', 'slice'])).annotate({ description: 'nextest partition strategy under which the command runs its part of a run split by --shard=<index>/<count>' }),
                moduleFilesEnvPrefixes: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Environment variable prefixes, one per lint library, under each of which every project receives a SHA-256 digest of its sorted .rs files' }),
            }),
        ).annotate({ description: 'Runs Cargo commands in order, up to the first a task fails, placing --package flags between args and passthroughArgs' }),
        packages: Schema.Record(Schema.String, Schema.String)
            .annotate({ description: 'Folder of each selected package by name, relative to the Nx workspace root' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        batchGroup: Schema.optionalKey(Schema.String).annotate({ description: 'Batched tasks with different group keys run in separate Cargo processes, as unified features or output naming no crate require' }),
        warnings: Schema.optionalKey(Schema.Literals(['warn', 'allow', 'deny'])).annotate({ description: 'Cargo build.warnings policy in effect, where deny fails each crate a lint warning names' }),
        outputs: executor.outputs,
    }).annotate({ description: 'Runs Cargo commands, batching tasks with matching invocations into one process and attributing compiler and nextest events per crate' }),
    (tasks, { root, projectGraph }) =>
        Effect.tryPromise({ try: () => createProjectFileMapUsingProjectGraph(projectGraph), catch: (cause) => new Cause.UnknownError(cause, 'Failed to read project file map for module digests') }).pipe(
            Effect.map((fileMap) =>
                Record.filter(
                    Record.map(fileMap, (files) => files.flatMap(({ file }) => (file.endsWith('.rs') ? [file] : [])).toSorted()),
                    Array.isReadonlyArrayNonEmpty,
                ),
            ),
            Effect.cached,
            Effect.map((rustFiles) =>
                Stream.paginate(
                    tasks.map(({ id, project, options, launch }) => ({ ...options, id, launch, project: project.name, folder: resolve(root, project.data.root), output: Array.empty<string>(), startTime: globalThis.Number.POSITIVE_INFINITY })),
                    Effect.fnUntraced(function* (planned) {
                        const clock = yield* Clock.Clock;
                        const { cwd, batchGroup, commands, __unparsed__, launch } = yield* Effect.fromOption(Array.head(planned));
                        const command = Array.headNonEmpty(commands);
                        const [index, , count] = launch.shard;
                        const partArgs = command.partition !== undefined && count > 1 ? [`--partition=${command.partition}:${index}/${count}`, '--no-tests=pass'] : [];
                        const [group, others] = Array.partition(planned, (task) =>
                            Equal.equals([task.cwd, task.batchGroup, task.commands[0], task.__unparsed__, task.launch.channels, task.launch.seed, task.launch.shard], [cwd, batchGroup, command, __unparsed__, launch.channels, launch.seed, launch.shard]) ? Result.succeed(task) : Result.fail(task),
                        );
                        const folders = Record.map(Record.fromEntries(group.flatMap(({ packages }) => Record.toEntries(packages))), (folder) => resolve(root, folder));
                        const startTime = clock.currentTimeMillisUnsafe();
                        const moduleEnv = command.moduleFilesEnvPrefixes === undefined ? {} : Record.fromEntries(Array.cartesianWith(command.moduleFilesEnvPrefixes, Record.toEntries(yield* rustFiles), (prefix, [project, files]) => [`${prefix}${project}`, hash('sha256', files.join('\n'))] as const));
                        const pkgArgs = Record.collect(folders, (name, folder) => `--package=${pathToFileURL(folder).href}#${name}`);
                        const passArgs = Array.match(command.passthroughArgs ?? [], { onEmpty: Array.empty<string>, onNonEmpty: Array.prepend('--') });
                        const handle = yield* ChildProcess.make('cargo', [...command.args, ...partArgs, ...pkgArgs, ...passArgs, ...__unparsed__], { cwd: resolve(root, cwd), env: { ...moduleEnv, ...command.env }, extendEnv: true, detached: false, stdin: 'ignore', stderr: 'pipe' }).pipe(
                            Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, launch.spawner),
                        );
                        const [lines, stderr, code] = yield* Effect.all(
                            [
                                handle.stdout.pipe(
                                    Stream.decodeText,
                                    Stream.splitLines,
                                    Stream.map((line) => ({ line, time: clock.currentTimeMillisUnsafe(), message: Option.getOrUndefined(decodeMessage(line)) })),
                                    Stream.tap(({ line, message }) => (message === undefined ? Console.log(line) : Effect.void)),
                                    Stream.runCollect,
                                ),
                                handle.stderr.pipe(Stream.decodeText, Stream.mkString),
                                handle.exitCode,
                            ],
                            { concurrency: 'unbounded' },
                        );
                        const ended = clock.currentTimeMillisUnsafe();
                        const events = lines.map(({ time, message }) => ({ time, owner: '', hasFailed: false, hasCompileFailed: false, hasWarned: false, isBuilt: false, hasBuildFailed: false, isTested: false, output: Array.empty<string>(), ...classifyEvent(message) }));
                        const eventsByFolder = Array.groupBy(events, ({ owner }) => folders[owner] ?? owner);
                        const groupFolders = new Set(group.map(Struct.get('folder')));
                        const warningsDenied = group.some((task) => task.warnings === 'deny');
                        yield* Effect.forEach(
                            Array.dedupe(
                                Record.keys(eventsByFolder)
                                    .filter((folder) => !groupFolders.has(folder))
                                    .flatMap((folder) => (eventsByFolder[folder] ?? []).flatMap(Struct.get('output'))),
                            ),
                            (line) => Console.log(line),
                            { discard: true },
                        );
                        const failingFolders = new Set(
                            events.flatMap((event) => {
                                const owner = folders[event.owner] ?? event.owner;
                                return event.hasCompileFailed || (warningsDenied && event.hasWarned && !groupFolders.has(owner)) ? [owner] : [];
                            }),
                        );
                        const failingProjects = new Set(Record.keys(Record.filter(projectGraph.nodes, ({ data }) => failingFolders.has(resolve(root, data.root)))));
                        const hasSuites = events.some(Struct.get('isTested'));
                        const results = group.map((task) => {
                            const ownEvents = eventsByFolder[task.folder] ?? [];
                            const isProven = hasSuites ? partArgs.length > 0 || ownEvents.some(Struct.get('isTested')) : code === 0 || (launch.channels === undefined && group.length > 1 && events.some(Struct.get('hasBuildFailed')) && ownEvents.some(Struct.get('isBuilt')));
                            const hasNoTests = code === 0 && !isProven;
                            const hasFailed = hasNoTests || ownEvents.some((event) => event.hasFailed || (event.hasWarned && task.warnings === 'deny'));
                            const hasPassed = !hasFailed && isProven && (failingProjects.size === 0 || failingProjects.isDisjointFrom(new Set(Traversal.from([task.project], (project) => (projectGraph.dependencies[project] ?? []).map(Struct.get('target')), true))));
                            const output = Array.dedupe([...task.output, ...ownEvents.flatMap(Struct.get('output')), ...(hasNoTests ? [`${task.project}: no tests to run\n`] : [])]);
                            return { ...task, hasFailed, hasPassed, output, startTime: Number.min(task.startTime, startTime), endTime: ownEvents.at(-1)?.time ?? ended };
                        });
                        const hasFailure = results.some(Struct.get('hasFailed'));
                        const isAlone = group.length === 1 && !hasFailure && results.some(({ hasPassed }) => !hasPassed);
                        yield* isAlone || String.isEmpty(stderr) ? Effect.void : Console.error(stderr.trimEnd());
                        const fallbackOutput = `${isAlone && String.isNonEmpty(stderr) ? `${stderr.trimEnd()}\n` : ''}${CommandLine.display(['cargo', ...command.args])} exited ${code}\n`;
                        const [nextTasks, taskResults] = Array.partition(results, ({ hasFailed, hasPassed, endTime, ...task }) => {
                            const next = Array.tailNonEmpty(task.commands);
                            const result =
                                hasFailure && !hasFailed && !hasPassed ? { success: false, status: 'skipped' as const, terminalOutput: task.output.join('') } : { success: hasPassed, terminalOutput: (hasFailed || hasPassed ? task.output : [...task.output, fallbackOutput]).join(''), startTime: task.startTime, endTime };
                            return hasPassed && Array.isReadonlyArrayNonEmpty(next) ? Result.succeed({ ...task, commands: next }) : Result.fail<BatchExecutorTaskResult>({ task: task.id, result });
                        });
                        return [taskResults, Option.liftPredicate([...others, ...nextTasks], Array.isReadonlyArrayNonEmpty)] as const;
                    }, Effect.scoped),
                ),
            ),
            Stream.unwrap,
        ),
    ({ commands }) => commands.some(({ partition }) => partition !== undefined),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { cargoExecutor };
