import { type ByteSize, Context, type Effect, type PlatformError } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Traffic {
    readonly bytes: ByteSize.ByteSize;
    readonly packets: number;
    readonly errors: number;
    readonly dropped: number;
}

// --- [SERVICES] ------------------------------------------------------------------------

class SystemSamples extends Context.Service<
    SystemSamples,
    {
        readonly interfaces: Effect.Effect<readonly { readonly name: string; readonly traffic: { readonly receive: Traffic; readonly transmit: Traffic } }[], PlatformError.PlatformError>;
        readonly memory: Effect.Effect<{ readonly used: ByteSize.ByteSize; readonly faults: number; readonly pageins: number; readonly pageouts: number; readonly swapins: number; readonly swapouts: number }, PlatformError.PlatformError>;
        readonly task: Effect.Effect<{ readonly threads: number; readonly virtual: ByteSize.ByteSize; readonly footprint: ByteSize.ByteSize; readonly descriptors: number; readonly disk: { readonly read: ByteSize.ByteSize; readonly write: ByteSize.ByteSize } }, PlatformError.PlatformError>;
    }
>()('@rasm/telemetry/system/SystemSamples') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SystemSamples };
