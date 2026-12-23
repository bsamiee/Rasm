import { join } from 'node:path';
import type { PostTasksExecution, TaskResult } from '@nx/devkit';
import { hashArray } from '@nx/devkit';
import { isCacheableTask } from '@nx/devkit/internal';
import { Array, Config, Effect, FileSystem, Option, Record, Schema, Struct } from 'effect';
import { Launch } from '#/launch';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const FILES = { attempt: 'attempt.json', outputs: 'outputs', record: 'record.json' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Commit = Schema.String.check(Schema.isPattern(/^(?:[0-9a-f]{40}|[0-9a-f]{64})$/v));

const Attempt = Schema.Struct({
    id: Schema.NonEmptyString,
    request: Schema.NonEmptyString,
    origin: Schema.Struct(Struct.Record(['host', 'worktree'], Schema.NonEmptyString)),
    source: Schema.Struct({ repository: Schema.NonEmptyString, ...Struct.Record(['base', 'head', 'staged', 'working'], Commit), products: Schema.Record(Schema.String, Schema.NonEmptyString) }),
    execution: Schema.Struct(Struct.Record(['worker', 'system', 'toolchain'], Schema.NonEmptyString)),
    selected: Schema.NonEmptyArray(Schema.NonEmptyString),
});

const Task = Schema.Struct({
    project: Schema.String,
    target: Schema.String,
    configuration: Schema.optional(Schema.String),
    hash: Schema.optional(Schema.String),
    cacheable: Schema.Boolean,
    continuous: Schema.Boolean,
    status: Schema.Literals(['success', 'failure', 'skipped', 'stopped', 'local-cache-kept-existing', 'local-cache', 'remote-cache'] as const satisfies readonly TaskResult['status'][]),
    code: Schema.Int,
    startTime: Schema.optional(Schema.Finite),
    endTime: Schema.optional(Schema.Finite),
    outputs: Schema.Array(Schema.String),
    terminalOutput: Schema.optional(Schema.String),
});

type Run = Effect.Success<ReturnType<typeof TaskRecord.open>>;

class TaskRecord extends Schema.Opaque<TaskRecord>()(
    Schema.Struct({
        version: Schema.Literal(1),
        invocation: Schema.NonEmptyString,
        attempt: Schema.optional(Attempt),
        startTime: Schema.Finite,
        endTime: Schema.Finite,
        batches: Schema.Array(Launch.Interval.cases.Batch),
        processes: Schema.Array(Launch.Interval.cases.Process),
        tasks: Schema.Record(Schema.String, Task),
    }),
) {
    static readonly Attempt = Attempt;

    static readonly missing = ({ attempt, tasks }: TaskRecord) => Array.difference(attempt?.selected ?? [], Record.keys(tasks));

    static readonly prepare = Effect.fnUntraced(function* (directory: string, attempt: typeof Attempt.Type) {
        const [fs, text] = yield* Effect.all([FileSystem.FileSystem, encodeAttempt(attempt)]);
        yield* fs.writeFileString(join(directory, FILES.attempt), text);
        return { [Launch.RUN.variable]: directory };
    });

    static readonly open = Effect.fnUntraced(function* (invocation: string) {
        const [fs, named] = yield* Effect.all([FileSystem.FileSystem, Config.option(Config.NonEmptyString(Launch.RUN.variable))]);
        const claimed = `${invocation}.json`;
        const local = Effect.map(fs.makeTempDirectoryScoped({ prefix: 'nx-run-' }), (directory) => ({ directory, attempt: undefined }));
        const { directory, attempt } = yield* Option.match(named, {
            onNone: () => local,
            onSome: (root) =>
                fs.rename(join(root, FILES.attempt), join(root, claimed)).pipe(
                    Effect.andThen(NxWorkspace.decodeFile(AttemptJson, claimed, { root })),
                    Effect.map((bound) => ({ directory: root, attempt: bound })),
                    Effect.catchReason('PlatformError', 'NotFound', () => local),
                ),
        });
        yield* fs.makeDirectory(join(directory, Launch.RUN.intervals), { recursive: true });
        return { directory, attempt, env: { [Launch.RUN.variable]: directory } };
    });

    static readonly collect = Effect.fnUntraced(function* ({ directory, attempt }: Run, { id, startTime, endTime, taskResults }: Parameters<PostTasksExecution>[1]) {
        const root = join(directory, Launch.RUN.intervals);
        const [intervals, unread] = yield* Effect.partition(yield* NxWorkspace.list(root), (file) => NxWorkspace.decodeFile(IntervalJson, file, { root }), { concurrency: 'unbounded' });
        yield* Effect.forEach(unread, (error) => Effect.logWarning(error.message), { discard: true });
        return TaskRecord.make({
            version: 1,
            invocation: id,
            attempt,
            startTime,
            endTime,
            batches: intervals.filter(Launch.Interval.guards.Batch),
            processes: intervals.filter(Launch.Interval.guards.Process),
            tasks: Record.map(taskResults, ({ task, status, code, terminalOutput }) => ({
                ...Struct.pick(task.target, ['project', 'target', 'configuration']),
                ...Struct.pick(task, ['hash', 'startTime', 'endTime', 'outputs']),
                cacheable: isCacheableTask(task),
                continuous: task.continuous === true,
                status,
                code,
                terminalOutput: attempt === undefined || terminalOutput === undefined ? undefined : join(FILES.outputs, hashArray([task.id])),
            })),
        });
    });

    static readonly publish = Effect.fnUntraced(function* ({ directory }: Run, record: TaskRecord, results: Record.ReadonlyRecord<string, TaskResult>) {
        const [fs, text] = yield* Effect.all([FileSystem.FileSystem, encodeRecord(record)]);
        const claimed = join(directory, `${record.invocation}.json`);
        yield* fs.makeDirectory(join(directory, FILES.outputs), { recursive: true });
        yield* Effect.forEach(
            Record.toEntries(record.tasks).flatMap(([id, { terminalOutput }]) => (terminalOutput === undefined ? [] : [[terminalOutput, results[id]?.terminalOutput ?? ''] as const])),
            ([at, output]) => fs.writeFileString(join(directory, at), output),
            { concurrency: 'unbounded', discard: true },
        );
        yield* fs.remove(join(directory, Launch.RUN.intervals), { recursive: true });
        yield* fs.writeFileString(claimed, text);
        yield* fs.rename(claimed, join(directory, FILES.record));
    });

    static readonly read = (directory: string) => NxWorkspace.decodeFile(RecordJson, FILES.record, { root: directory });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const AttemptJson = Schema.fromJsonString(Attempt);
const IntervalJson = Schema.fromJsonString(Launch.Interval);
const RecordJson = Schema.fromJsonString(TaskRecord);
const encodeAttempt = Schema.encodeEffect(AttemptJson);
const encodeRecord = Schema.encodeEffect(RecordJson);

// --- [EXPORTS] -------------------------------------------------------------------------

export { TaskRecord };
