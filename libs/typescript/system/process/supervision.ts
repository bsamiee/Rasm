import { DateTime, Record, Schema, Struct } from 'effect';
import { Signal } from '#/signal';

// --- [TYPES] ---------------------------------------------------------------------------

const Owner = Schema.Struct({ pid: Schema.Int.check(Schema.isGreaterThan(1)), instance: Schema.String });

class Supervision extends Schema.Class<Supervision, { readonly brand: unique symbol }>('@rasm/process/supervision/Supervision')({
    pid: Owner.fields.pid,
    start: Schema.DateTimeUtcFromMillis,
    folder: Schema.String.check(Schema.isStartingWith('/')),
    instance: Schema.optionalKey(Owner.fields.instance),
    owner: Owner,
    session: Schema.String,
}) {
    static readonly Worker = this.mapFields((fields) => Struct.omit(fields, ['owner', 'session']));
    static readonly Exit = Schema.Struct({ code: Schema.Int, end: Schema.DateTimeUtcFromMillis });
    static readonly Idle = Schema.Struct({ count: Schema.Int.check(Schema.isGreaterThan(0)), cpu: Schema.toCodecJson(Schema.Duration), write: Schema.optionalKey(Schema.Struct({ path: Schema.String, modified: Schema.DateTimeUtcFromMillis })) });
    static readonly Reservation = Schema.Struct({ folder: this.fields.folder });

    static readonly Request = Schema.TaggedUnion({
        Start: { command: Schema.String, args: Schema.Array(Schema.String), destination: Schema.Union([Schema.String, this.Reservation]), cwd: Schema.optional(Schema.String), env: Schema.optional(Schema.Record(Schema.String, Schema.NullOr(Schema.String))), extendEnv: Schema.Boolean },
        Wait: { process: this.Worker, quiet: Schema.optional(Schema.toCodecJson(Schema.Duration)) },
        Signal: { process: this.Worker, signal: Schema.toType(Signal) },
        Stop: { process: this.Worker, grace: Schema.toCodecJson(Schema.Duration) },
        Release: { process: this.Worker },
    });

    static files(folder?: string) {
        const entries = Struct.Record(['reserved', 'receipt', 'stdout', 'stderr', 'exit', 'status', 'members', 'stop', 'released'], folder);
        return { ...Record.map(entries, (root, name) => (root === undefined ? name : `${root}/${name}`)), pending: `${folder ?? '.'}.pending` };
    }

    matches({ pid, folder, instance, start }: typeof Supervision.Worker.Type) {
        return pid === this.pid && folder === this.folder && (instance === undefined ? DateTime.Equivalence(start, this.start) : instance === this.instance);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Supervision };
