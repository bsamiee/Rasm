import { type ByteSize, Context, type Effect, type PlatformError } from 'effect';

// --- [SERVICES] ------------------------------------------------------------------------

class SystemSamples extends Context.Service<
    SystemSamples,
    {
        readonly interfaces: Effect.Effect<readonly { readonly name: string; readonly traffic: Readonly<Record<'receive' | 'transmit', { readonly bytes: ByteSize.ByteSize; readonly packets: number; readonly errors: number; readonly dropped: number }>> }[], PlatformError.PlatformError>;
        readonly memory: Effect.Effect<{ readonly used: ByteSize.ByteSize; readonly faults: number; readonly pageins: number; readonly pageouts: number; readonly swapins: number; readonly swapouts: number }, PlatformError.PlatformError>;
        readonly task: Effect.Effect<{ readonly threads: number; readonly virtual: ByteSize.ByteSize; readonly footprint: ByteSize.ByteSize; readonly descriptors: number; readonly disk: Readonly<Record<'read' | 'write', ByteSize.ByteSize>> }, PlatformError.PlatformError>;
    }
>()('@rasm/telemetry/system-samples/SystemSamples') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SystemSamples };
