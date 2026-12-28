import { DateTime, Schema } from 'effect';
import { Signal } from '#/signal';

// --- [TYPES] ---------------------------------------------------------------------------

const Target = { process: Schema.Struct({ pid: Schema.Int.check(Schema.isGreaterThan(1)), start: Schema.DateTimeUtcFromMillis, folder: Schema.String.check(Schema.isStartingWith('/')), instance: Schema.optionalKey(Schema.String) }) };

class Supervision extends Schema.Class<Supervision, { readonly brand: unique symbol }>('@rasm/process/supervision/Supervision')({ ...Target.process.fields, owner: Schema.Struct({ pid: Schema.Int, instance: Schema.String }), session: Schema.optionalKey(Schema.String) }) {
    static readonly Exit = Schema.Struct({ code: Schema.Int, end: Schema.DateTimeUtcFromMillis });
    static readonly Request = Schema.TaggedUnion({
        Start: {
            command: Schema.String,
            args: Schema.Array(Schema.String),
            folder: Schema.Union([Schema.String, Schema.Struct({ reserved: Target.process.fields.folder })]),
            cwd: Schema.optional(Schema.String),
            env: Schema.optional(Schema.Record(Schema.String, Schema.NullOr(Schema.String))),
            extendEnv: Schema.Boolean,
        },
        Wait: Target,
        Signal: { ...Target, signal: Schema.toType(Signal) },
        Stop: { ...Target, grace: Schema.toCodecJson(Schema.Duration) },
        Release: Target,
    });

    static reservation(folder: string) {
        return `${folder}.pending`;
    }

    matches({ pid, folder, instance, start }: typeof Target.process.Type) {
        return pid === this.pid && folder === this.folder && (instance === undefined ? DateTime.Equivalence(start, this.start) : instance === this.instance);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Supervision };
