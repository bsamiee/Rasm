import { Context, type Effect, type LogLevel, type PlatformError } from 'effect';

// --- [SERVICES] ------------------------------------------------------------------------

class SystemLog extends Context.Service<
    SystemLog,
    {
        readonly open: (subsystem: string) => Effect.Effect<(category: string, severity: LogLevel.LogLevel, message: () => string) => void, PlatformError.PlatformError>;
    }
>()('@rasm/telemetry/logs/system/SystemLog') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SystemLog };
