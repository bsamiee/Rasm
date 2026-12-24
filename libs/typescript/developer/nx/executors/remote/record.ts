import type { TaskResult } from '@nx/devkit';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class TaskRecord extends Schema.Opaque<TaskRecord>()(
    Schema.Struct({
        id: Schema.NonEmptyString,
        startTime: Schema.Finite,
        endTime: Schema.Finite,
        taskResults: Schema.Record(
            Schema.String,
            Schema.Struct({
                task: Schema.Struct({ target: Schema.Struct({ project: Schema.String, target: Schema.String, configuration: Schema.optional(Schema.String) }), hash: Schema.optional(Schema.String), startTime: Schema.optional(Schema.Finite), endTime: Schema.optional(Schema.Finite) }),
                status: Schema.Literals(['success', 'failure', 'skipped', 'stopped', 'local-cache-kept-existing', 'local-cache', 'remote-cache'] as const satisfies readonly TaskResult['status'][]),
                code: Schema.Int,
                terminalOutput: Schema.optional(Schema.String),
            }),
        ),
    }),
) {
    static readonly invocation = 'NX_TASK_REQUEST';
    static readonly variable = 'NX_TASK_RECORD';
    static readonly Json = Schema.fromJsonString(TaskRecord);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TaskRecord };
