import { type ByteSize, Context, type Effect, type LogLevel, type PlatformError, Record, Schema, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Traffic {
    readonly bytes: ByteSize.ByteSize;
    readonly packets: number;
    readonly errors: number;
    readonly dropped: number;
}

// --- [ERRORS] --------------------------------------------------------------------------

class TelemetryError extends Schema.TaggedError<TelemetryError, { readonly brand: unique symbol }>()('TelemetryError', {
    reason: Schema.TaggedUnion({ Unavailable: {} }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: TelemetryError['reason'], subject: string) => (cause?: unknown) => TelemetryError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: [subject, String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].join(' ') });
    static readonly unavailable = (subject: string) => TelemetryError.of({ _tag: 'Unavailable' }, subject);
}

// --- [SERVICES] ------------------------------------------------------------------------

class SystemLog extends Context.Service<SystemLog, { readonly open: (subsystem: string) => Effect.Effect<(category: string, severity: LogLevel.Severity, message: () => string) => void, TelemetryError> }>()('@rasm/telemetry/system/SystemLog') {}
class SystemSamples extends Context.Service<
    SystemSamples,
    {
        readonly interfaces: Effect.Effect<readonly { readonly name: string; readonly traffic: { readonly receive: Traffic; readonly transmit: Traffic } }[], PlatformError.PlatformError>;
        readonly memory: Effect.Effect<{ readonly used: ByteSize.ByteSize; readonly faults: number; readonly pageins: number; readonly pageouts: number; readonly swapins: number; readonly swapouts: number }, PlatformError.PlatformError>;
        readonly task: Effect.Effect<{ readonly threads: number; readonly virtual: ByteSize.ByteSize; readonly footprint: ByteSize.ByteSize; readonly descriptors: number; readonly disk: { readonly read: ByteSize.ByteSize; readonly write: ByteSize.ByteSize } }, PlatformError.PlatformError>;
    }
>()('@rasm/telemetry/system/SystemSamples') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SystemLog, SystemSamples, TelemetryError };
