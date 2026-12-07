import { hash } from 'node:crypto';
import { dirname, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { createProjectFileMapUsingProjectGraph } from '@nx/devkit';
import { type BatchExecutorTaskResult, findAllProjectNodeDependencies } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { Array, Cause, Clock, Console, Context, Effect, Equal, Match, Option, Order, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { ChildProcess, CommandLine } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

interface cargo {
    readonly cwd: string;
    readonly commands: Array.NonEmptyReadonlyArray<{ readonly args: Array.NonEmptyReadonlyArray<string>; readonly passthroughArgs?: readonly string[]; readonly env?: Record.ReadonlyRecord<string, string>; readonly expectTestSuites?: boolean }>;
    readonly packages?: Record.ReadonlyRecord<string, string>;
    readonly batchGroup?: string;
    readonly moduleFilesEnvPrefix?: string;
    readonly outputs?: readonly string[];
}

// --- [MODELS] --------------------------------------------------------------------------

class CargoCommand extends Schema.Opaque<CargoCommand>()(
    Schema.Struct({
        args: Schema.NonEmptyArray(Schema.String),
        passthroughArgs: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        expectTestSuites: Schema.optionalKey(Schema.Boolean),
    }),
) {}

const CompilerMessage = Schema.Struct({
    reason: Schema.Literal('compiler-message'),
    manifest_path: Schema.String,
    message: Schema.Struct({ level: Schema.String, rendered: Schema.NullOr(Schema.String) }),
});

const CompilerArtifact = Schema.Struct({
    reason: Schema.Literal('compiler-artifact'),
    manifest_path: Schema.String,
    target: Schema.Struct({ kind: Schema.Array(Schema.String) }),
});

const BuildFinished = Schema.Struct({
    reason: Schema.Literal('build-finished'),
    success: Schema.Literal(false),
});

const TestSuite = Schema.Struct({
    type: Schema.Literal('suite'),
    event: Schema.Literals(['ok', 'failed']),
    nextest: Schema.Struct({ crate: Schema.String }),
});

const FailedTest = Schema.Struct({
    type: Schema.Literal('test'),
    event: Schema.Literal('failed'),
    name: Schema.String,
    stdout: Schema.optionalKey(Schema.String),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMessage = Schema.decodeOption(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown)));

const classifyEvent = Match.type<unknown>().pipe(
    Match.when(Schema.is(CompilerMessage), ({ manifest_path, message: { level, rendered } }) => ({
        owner: dirname(manifest_path),
        failed: level.startsWith('error'),
        compileFailed: level.startsWith('error'),
        said: Array.fromNullishOr(rendered),
    })),
    Match.when(Schema.is(CompilerArtifact), ({ manifest_path, target: { kind } }) => ({
        owner: dirname(manifest_path),
        built: !kind.includes('custom-build'),
    })),
    Match.when(Schema.is(BuildFinished), () => ({ halted: true })),
    Match.when(Schema.is(TestSuite), ({ event, nextest: { crate } }) => ({
        owner: crate,
        tested: true,
        failed: event === 'failed',
    })),
    Match.when(Schema.is(FailedTest), ({ name, stdout }) => ({
        owner: Array.headNonEmpty(String.split(name, '::')),
        failed: true,
        said: [`${name}\n${stdout ?? ''}`],
    })),
    Match.orElse(() => ({})),
);

// --- [SERVICES] ------------------------------------------------------------------------

class RustFiles extends Context.Service<RustFiles, Effect.Effect<Record.ReadonlyRecord<string, readonly string[]>, Cause.UnknownError>>()('@rasm/nx-rust/executors/cargo/executor/RustFiles') {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const cargo = executor.batch(
    Schema.Struct({
        cwd: Schema.String.annotate({ description: 'Cargo workspace root, relative to the Nx workspace root' }),
        commands: Schema.NonEmptyArray(CargoCommand).annotate({
            description: 'Cargo invocations run sequentially up to the first failure, with --package flags placed between args and passthroughArgs',
        }),
        packages: Schema.Record(Schema.String, Schema.String)
            .annotate({ description: 'Folder of each selected package by name, relative to the Nx workspace root' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        batchGroup: Schema.optionalKey(Schema.String).annotate({ description: 'Batched tasks with different group keys run in separate Cargo processes, preventing unintended feature unification' }),
        moduleFilesEnvPrefix: Schema.optionalKey(Schema.String).annotate({ description: 'Environment variable prefix under which each project receives a SHA-256 digest of its sorted .rs files' }),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Paths declared as task outputs via {options.outputs.<n>}' }),
    }).annotate({
        description: 'Runs Cargo commands, batching tasks with matching invocations into one process and attributing compiler and nextest events per crate',
    }),
    (tasks, { root, projectGraph }) =>
        Stream.paginate(
            tasks.map(({ id, project, options }) => ({ ...options, id, project: project.name, at: resolve(root, project.data.root), said: Array.empty<string>(), startTime: Number.POSITIVE_INFINITY })),
            Effect.fnUntraced(function* (planned) {
                const clock = yield* Clock.Clock;
                const { cwd, batchGroup, moduleFilesEnvPrefix, commands, __unparsed__ } = planned.reduce(Order.max(Order.mapInput(Order.Number, (task) => task.commands.length)), yield* Effect.fromOption(Array.head(planned)));
                const command = Array.headNonEmpty(commands);
                const [group, others] = Array.partition(planned, (task) => (Equal.equals([task.cwd, task.batchGroup, task.moduleFilesEnvPrefix, task.commands[0], task.__unparsed__], [cwd, batchGroup, moduleFilesEnvPrefix, command, __unparsed__]) ? Result.succeed(task) : Result.fail(task)));
                const folders = Record.map(Record.fromEntries(group.flatMap(({ packages }) => Record.toEntries(packages))), (folder) => resolve(root, folder));
                const startTime = clock.currentTimeMillisUnsafe();
                const handle = yield* ChildProcess.make('cargo', [...command.args, ...Record.collect(folders, (name, folder) => `--package=${pathToFileURL(folder).href}#${name}`), ...Array.match(command.passthroughArgs ?? [], { onEmpty: Array.empty<string>, onNonEmpty: Array.prepend('--') }), ...__unparsed__], {
                    cwd: resolve(root, cwd),
                    env: { ...(moduleFilesEnvPrefix === undefined ? {} : Record.mapEntries(yield* yield* RustFiles, (files, project) => [`${moduleFilesEnvPrefix}${project}`, hash('sha256', files.join('\n'))])), ...command.env },
                    extendEnv: true,
                    detached: false,
                    stdin: 'inherit',
                    stderr: 'inherit',
                });
                const [lines, code] = yield* handle.stdout.pipe(
                    Stream.decodeText,
                    Stream.splitLines,
                    Stream.map((line) => ({ line, at: clock.currentTimeMillisUnsafe(), message: Option.getOrUndefined(decodeMessage(line)) })),
                    Stream.tap(({ line, message }) => Effect.when(Console.log(line), Effect.succeed(message === undefined))),
                    Stream.runCollect,
                    Effect.zip(handle.exitCode, { concurrent: true }),
                );
                const ended = clock.currentTimeMillisUnsafe();
                const events = lines.map(({ at, message }) => ({ at, owner: '', failed: false, compileFailed: false, built: false, halted: false, tested: false, said: Array.empty<string>(), ...classifyEvent(message) }));
                const owned = Array.groupBy(events, ({ owner }) => folders[owner] ?? owner);
                yield* Effect.forEach(Array.dedupe(Array.difference(Record.keys(owned), group.map(Struct.get('at'))).flatMap((folder) => (owned[folder] ?? []).flatMap(Struct.get('said')))), Console.log, { discard: true });
                const failing = new Set(events.filter(Struct.get('compileFailed')).map(({ owner }) => folders[owner] ?? owner));
                const broken = new Set(Record.keys(Record.filter(projectGraph.nodes, ({ data }) => failing.has(resolve(root, data.root)))));
                const results = group.map((task) => {
                    const own = owned[task.at] ?? [];
                    const proven = command.expectTestSuites === true ? own.some(Struct.get('tested')) : code === 0 || (events.some(Struct.get('halted')) && own.some(Struct.get('built')));
                    const empty = code === 0 && !proven;
                    return {
                        ...task,
                        failed: empty || own.some(Struct.get('failed')),
                        passed: proven && (broken.size === 0 || broken.isDisjointFrom(new Set(findAllProjectNodeDependencies(task.project, projectGraph)))),
                        said: Array.dedupe([...task.said, ...own.flatMap(Struct.get('said')), ...(empty ? [`${task.project}: no tests to run\n`] : [])]),
                        startTime: Math.min(task.startTime, startTime),
                        endTime: own.at(-1)?.at ?? ended,
                    };
                });
                const attributed = results.some(Struct.get('failed'));
                const [left, settled] = Array.partition(results, ({ failed, passed, endTime, ...task }) => {
                    const [success, next] = [passed && !failed, Array.tailNonEmpty(task.commands)];
                    return success && Array.isReadonlyArrayNonEmpty(next)
                        ? Result.succeed({ ...task, commands: next })
                        : Result.fail<BatchExecutorTaskResult>({
                              task: task.id,
                              result: attributed && !failed && !passed ? { success, status: 'skipped', terminalOutput: '' } : { success, terminalOutput: (failed || passed ? task.said : [...task.said, `${CommandLine.display(['cargo', ...command.args])} exited ${code}\n`]).join(''), startTime: task.startTime, endTime },
                          });
                });
                return [settled, Option.liftPredicate([...others, ...left], Array.isReadonlyArrayNonEmpty)] as const;
            }, Effect.scoped),
        ).pipe(
            Stream.provideServiceEffect(
                RustFiles,
                Effect.tryPromise({
                    try: () => createProjectFileMapUsingProjectGraph(projectGraph),
                    catch: (cause) => new Cause.UnknownError(cause, 'Failed to read project file map for module digests'),
                }).pipe(
                    Effect.map((fileMap) =>
                        Record.filter(
                            Record.map(fileMap, (files) => files.map(Struct.get('file')).filter(String.endsWith('.rs')).toSorted()),
                            Array.isReadonlyArrayNonEmpty,
                        ),
                    ),
                    Effect.cached,
                ),
            ),
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { cargo };
