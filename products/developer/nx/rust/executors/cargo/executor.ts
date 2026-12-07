import { hash } from 'node:crypto';
import { dirname, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { createProjectFileMapUsingProjectGraph, type ProjectGraph } from '@nx/devkit';
import { type BatchExecutorTaskResult, findAllProjectNodeDependencies } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { Array, Cause, Clock, Console, Effect, Equal, Match, Option, Record, Result, Schema, Stream, String, Struct } from 'effect';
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

interface PlannedTask {
    readonly id: string;
    readonly project: string;
    readonly at: string;
    readonly cwd: string;
    readonly commands: Array.NonEmptyReadonlyArray<CargoCommand>;
    readonly packages: Record.ReadonlyRecord<string, string>;
    readonly batchGroup?: string | undefined;
    readonly moduleFilesEnvPrefix?: string | undefined;
    readonly __unparsed__: readonly string[];
    readonly said: readonly string[];
    readonly startTime: number;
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

const cacheRustFiles = (projectGraph: ProjectGraph) =>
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
    );

const runBatchStep = (root: string, projectGraph: ProjectGraph, readRustFiles: Effect.Effect<Record.ReadonlyRecord<string, readonly string[]>, Cause.UnknownError>) =>
    Effect.fnUntraced(function* (planned: readonly PlannedTask[]) {
        const clock = yield* Clock.Clock;
        const first = yield* Effect.fromOption(Array.head(planned));
        const lead = planned.reduce((best, item) => (item.commands.length > best.commands.length ? item : best), first);
        const { cwd, batchGroup, moduleFilesEnvPrefix, commands, __unparsed__: words } = lead;
        const command = Array.headNonEmpty(commands);
        const [group, others] = Array.partition(planned, (task) => (Equal.equals([task.cwd, task.batchGroup, task.moduleFilesEnvPrefix, task.commands[0], task.__unparsed__], [cwd, batchGroup, moduleFilesEnvPrefix, command, words]) ? Result.succeed(task) : Result.fail(task)));
        const folders = Record.map(Record.fromEntries(group.flatMap(({ packages }) => Record.toEntries(packages))), (at) => resolve(root, at));
        const moduleEnv = moduleFilesEnvPrefix === undefined ? {} : Record.mapEntries(yield* readRustFiles, (files, project) => [`${moduleFilesEnvPrefix}${project}`, hash('sha256', files.join('\n'))]);
        const startTime = clock.currentTimeMillisUnsafe();
        const argv = [...command.args, ...Record.collect(folders, (name, at) => `--package=${pathToFileURL(at).href}#${name}`), ...(command.passthroughArgs !== undefined && command.passthroughArgs.length > 0 ? ['--', ...command.passthroughArgs] : []), ...words];
        const handle = yield* ChildProcess.make('cargo', argv, {
            cwd: resolve(root, cwd),
            env: { ...moduleEnv, ...command.env },
            extendEnv: true,
            detached: false,
            stdin: 'inherit',
            stderr: 'inherit',
        });
        const [lines, code] = yield* handle.stdout.pipe(
            Stream.decodeText,
            Stream.splitLines,
            Stream.map((line) => ({ line, at: clock.currentTimeMillisUnsafe(), message: Option.getOrUndefined(decodeMessage(line)) })),
            Stream.tap(({ line, message }) => (message === undefined ? Console.log(line) : Effect.void)),
            Stream.runCollect,
            Effect.zip(handle.exitCode, { concurrent: true }),
        );
        const ended = clock.currentTimeMillisUnsafe();
        const events = lines.map(({ at, message }) => ({ at, owner: '', failed: false, compileFailed: false, built: false, halted: false, tested: false, said: Array.empty<string>(), ...classifyEvent(message) }));
        const owned = Array.groupBy(events, ({ owner }) => folders[owner] ?? owner);
        const foreign = Array.difference(Record.keys(owned), group.map(Struct.get('at'))).flatMap((at) => owned[at] ?? []);
        yield* Effect.forEach(Array.dedupe(foreign.flatMap(Struct.get('said'))), (text) => Console.log(text), { discard: true });
        const failing = new Set(events.filter(Struct.get('compileFailed')).map(({ owner }) => folders[owner] ?? owner));
        const broken = new Set(Record.keys(Record.filter(projectGraph.nodes, ({ data }) => failing.has(resolve(root, data.root)))));
        const expectSuites = command.expectTestSuites === true;
        const results = group.map((task) => {
            const own = owned[task.at] ?? [];
            const proven = expectSuites ? own.some(Struct.get('tested')) : code === 0 || (events.some(Struct.get('halted')) && own.some(Struct.get('built')));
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
            const said = failed || passed ? task.said : [...task.said, `${CommandLine.display(['cargo', ...command.args])} exited ${code}\n`];
            const result = attributed && !failed && !passed ? { success, status: 'skipped' as const, terminalOutput: '' } : { success, terminalOutput: said.join(''), startTime: task.startTime, endTime };
            return success && Array.isReadonlyArrayNonEmpty(next) ? Result.succeed({ ...task, commands: next }) : Result.fail<BatchExecutorTaskResult>({ task: task.id, result });
        });
        return [settled, Option.liftPredicate([...others, ...left], Array.isReadonlyArrayNonEmpty)] as const;
    }, Effect.scoped);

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
        cacheRustFiles(projectGraph).pipe(
            Effect.map((readRustFiles) =>
                Stream.paginate(
                    tasks.map(({ id, project, options }): PlannedTask => ({ ...options, id, project: project.name, at: resolve(root, project.data.root), said: Array.empty<string>(), startTime: Number.POSITIVE_INFINITY })),
                    runBatchStep(root, projectGraph, readRustFiles),
                ),
            ),
            Stream.unwrap,
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { cargo };
