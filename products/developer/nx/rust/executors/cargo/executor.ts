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
        failed: level.startsWith('error'),
        compileFailed: level.startsWith('error'),
        warned: level === 'warning',
        output: Array.fromNullishOr(rendered),
    })),
    Match.when(Schema.is(Schema.Struct({ reason: Schema.Literal('compiler-artifact'), manifest_path: Schema.String, target: Schema.Struct({ kind: Schema.Array(Schema.String) }) })), ({ manifest_path, target: { kind } }) => ({ owner: dirname(manifest_path), built: !kind.includes('custom-build') })),
    Match.when(Schema.is(Schema.Struct({ reason: Schema.Literal('build-finished'), success: Schema.Literal(false) })), () => ({ buildFailed: true })),
    Match.when(Schema.is(Schema.Struct({ type: Schema.Literal('suite'), event: Schema.Literals(['ok', 'failed']), nextest: Schema.Struct({ crate: Schema.String }) })), ({ event, nextest: { crate } }) => ({ owner: crate, tested: true, failed: event === 'failed' })),
    Match.when(Schema.is(Schema.Struct({ type: Schema.Literal('test'), event: Schema.Literal('failed'), name: Schema.String, stdout: Schema.optionalKey(Schema.String) })), ({ name, stdout }) => ({ owner: Array.headNonEmpty(String.split(name, '::')), failed: true, output: [`${name}\n${stdout ?? ''}`] })),
    Match.orElse(() => ({})),
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const runCargo = executor.batch(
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
                    tasks.map(({ id, project, options, launch }) => ({ ...options, id, launch, project: project.name, at: resolve(root, project.data.root), output: Array.empty<string>(), startTime: globalThis.Number.POSITIVE_INFINITY })),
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
                                    Stream.map((line) => ({ line, at: clock.currentTimeMillisUnsafe(), message: Option.getOrUndefined(decodeMessage(line)) })),
                                    Stream.tap(({ line, message }) => (message === undefined ? Console.log(line) : Effect.void)),
                                    Stream.runCollect,
                                ),
                                handle.stderr.pipe(Stream.decodeText, Stream.mkString),
                                handle.exitCode,
                            ],
                            { concurrency: 'unbounded' },
                        );
                        const ended = clock.currentTimeMillisUnsafe();
                        const events = lines.map(({ at, message }) => ({ at, owner: '', failed: false, compileFailed: false, warned: false, built: false, buildFailed: false, tested: false, output: Array.empty<string>(), ...classifyEvent(message) }));
                        const owned = Array.groupBy(events, ({ owner }) => folders[owner] ?? owner);
                        const groupFolders = new Set(group.map(Struct.get('at')));
                        const warningsDenied = group.some((task) => task.warnings === 'deny');
                        yield* Effect.forEach(
                            Array.dedupe(
                                Record.keys(owned)
                                    .filter((folder) => !groupFolders.has(folder))
                                    .flatMap((folder) => (owned[folder] ?? []).flatMap(Struct.get('output'))),
                            ),
                            (line) => Console.log(line),
                            { discard: true },
                        );
                        const failingFolders = new Set(
                            events.flatMap((event) => {
                                const owner = folders[event.owner] ?? event.owner;
                                return event.compileFailed || (warningsDenied && event.warned && !groupFolders.has(owner)) ? [owner] : [];
                            }),
                        );
                        const failingProjects = new Set(Record.keys(Record.filter(projectGraph.nodes, ({ data }) => failingFolders.has(resolve(root, data.root)))));
                        const hasSuites = events.some(Struct.get('tested'));
                        const results = group.map((task) => {
                            const own = owned[task.at] ?? [];
                            const proven = hasSuites ? partArgs.length > 0 || own.some(Struct.get('tested')) : code === 0 || (launch.channels === undefined && group.length > 1 && events.some(Struct.get('buildFailed')) && own.some(Struct.get('built')));
                            const empty = code === 0 && !proven;
                            const failed = empty || own.some((event) => event.failed || (event.warned && task.warnings === 'deny'));
                            const passed = !failed && proven && (failingProjects.size === 0 || failingProjects.isDisjointFrom(new Set(Traversal.from([task.project], (project) => (projectGraph.dependencies[project] ?? []).map(Struct.get('target')), true))));
                            const output = Array.dedupe([...task.output, ...own.flatMap(Struct.get('output')), ...(empty ? [`${task.project}: no tests to run\n`] : [])]);
                            return { ...task, failed, passed, output, startTime: Number.min(task.startTime, startTime), endTime: own.at(-1)?.at ?? ended };
                        });
                        const attributed = results.some(Struct.get('failed'));
                        const alone = group.length === 1 && !attributed && results.some(({ passed }) => !passed);
                        yield* alone || String.isEmpty(stderr) ? Effect.void : Console.error(stderr.trimEnd());
                        const fallbackOutput = `${alone && String.isNonEmpty(stderr) ? `${stderr.trimEnd()}\n` : ''}${CommandLine.display(['cargo', ...command.args])} exited ${code}\n`;
                        const [left, settled] = Array.partition(results, ({ failed, passed, endTime, ...task }) => {
                            const next = Array.tailNonEmpty(task.commands);
                            const result = attributed && !failed && !passed ? { success: false, status: 'skipped' as const, terminalOutput: task.output.join('') } : { success: passed, terminalOutput: (failed || passed ? task.output : [...task.output, fallbackOutput]).join(''), startTime: task.startTime, endTime };
                            return passed && Array.isReadonlyArrayNonEmpty(next) ? Result.succeed({ ...task, commands: next }) : Result.fail<BatchExecutorTaskResult>({ task: task.id, result });
                        });
                        return [settled, Option.liftPredicate([...others, ...left], Array.isReadonlyArrayNonEmpty)] as const;
                    }, Effect.scoped),
                ),
            ),
            Stream.unwrap,
        ),
    ({ commands }) => commands.some(({ partition }) => partition !== undefined),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runCargo };
