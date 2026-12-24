import type { TaskResult } from '@nx/devkit';
import { Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Attempt = Schema.Struct({ ...Struct.Record(['request', 'id', 'origin', 'worker', 'system'], Schema.NonEmptyString), source: Schema.Struct(Struct.Record(['base', 'head', 'staged', 'working'], Schema.NonEmptyString)), selected: Schema.NonEmptyArray(Schema.NonEmptyString) });

class TaskRecord extends Schema.Opaque<TaskRecord>()(
    Schema.Struct({
        version: Schema.Literal(1),
        attempt: Schema.optional(Attempt),
        id: Schema.NonEmptyString,
        startTime: Schema.Finite,
        endTime: Schema.Finite,
        taskResults: Schema.Record(
            Schema.String,
            Schema.Struct({
                task: Schema.Struct({
                    target: Schema.Struct({ project: Schema.String, target: Schema.String, configuration: Schema.optional(Schema.String) }),
                    outputs: Schema.Array(Schema.String),
                    hash: Schema.optional(Schema.String),
                    cache: Schema.optional(Schema.Boolean),
                    continuous: Schema.optional(Schema.Boolean),
                    startTime: Schema.optional(Schema.Finite),
                    endTime: Schema.optional(Schema.Finite),
                }),
                status: Schema.Literals(['success', 'failure', 'skipped', 'stopped', 'local-cache-kept-existing', 'local-cache', 'remote-cache'] as const satisfies readonly TaskResult['status'][]),
                code: Schema.Int,
                terminalOutput: Schema.optional(Schema.String),
            }),
        ),
    }),
) {
    static readonly Attempt = Schema.fromJsonString(Attempt);
    static readonly invocation = 'NX_TASK_REQUEST';
    static readonly request = 'NX_TASK_ATTEMPT';
    static readonly variable = 'NX_TASK_RECORD';
    static readonly Json = Schema.fromJsonString(TaskRecord);
    static readonly role = (attempt: TaskRecord['attempt']): 'controller' | 'worker' => (attempt === undefined ? 'controller' : 'worker');
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TaskRecord };
