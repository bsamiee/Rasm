import { SystemLog } from '@rasm/telemetry/logs/system';
import { Context, Effect, Layer, type LogLevel, PlatformError } from 'effect';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [VALUES] --------------------------------------------------------------------------

const { OS_LOG_TYPE_DEBUG, OS_LOG_TYPE_INFO, OS_LOG_TYPE_DEFAULT, OS_LOG_TYPE_ERROR, OS_LOG_TYPE_FAULT } = sdk.constants;
const { darwin_unified_log_privacy_private, darwin_unified_log_privacy_public } = sdk.enumerations.darwin_unified_log_privacy;
const PRIVACY = { private: darwin_unified_log_privacy_private, public: darwin_unified_log_privacy_public };
const SEVERITIES = { Trace: OS_LOG_TYPE_DEBUG, Debug: OS_LOG_TYPE_DEBUG, Info: OS_LOG_TYPE_INFO, Warn: OS_LOG_TYPE_DEFAULT, Error: OS_LOG_TYPE_ERROR, Fatal: OS_LOG_TYPE_FAULT, All: undefined, None: undefined } satisfies Record<LogLevel.LogLevel, number | undefined>;

// --- [TYPES] ---------------------------------------------------------------------------

const Privacy = Context.Reference<keyof typeof PRIVACY>('@rasm/darwin/telemetry/unified-log/Privacy', { defaultValue: () => 'private' });

// --- [COMPOSITION] ---------------------------------------------------------------------

const make = Effect.gen(function* () {
    const { functions } = yield* Ffi;
    const [handles, privacy] = yield* Effect.all([Ffi.scopedStack, Privacy]);
    return {
        open: Effect.fnUntraced(function* (subsystem: string) {
            yield* subsystem.includes('\0') ? Effect.fail(PlatformError.badArgument({ module: SystemLog.key, method: 'open', description: 'subsystem contains NUL byte' })) : Effect.void;
            yield* handles.disposed ? Effect.fail(PlatformError.systemError({ _tag: 'BadResource', module: SystemLog.key, method: 'open', pathOrDescriptor: subsystem, description: 'unified log closed' })) : Effect.void;
            const logs = new Map<string, bigint>();
            const logOf = (category: string) => logs.getOrInsertComputed(category, (name) => handles.adopt(functions.darwin_unified_log_open(subsystem, toText(name)), functions.darwin_unified_log_close));
            return (category: string, severity: LogLevel.LogLevel, message: () => string) => {
                const type = handles.disposed ? undefined : SEVERITIES[severity];
                return type !== undefined && functions.darwin_unified_log_is_enabled(logOf(category), type) !== 0 && functions.darwin_unified_log_write(logOf(category), type, toText(message()), PRIVACY[privacy]);
            };
        }),
    };
});

const layerNoDeps = Layer.effect(SystemLog, make);

const UnifiedLog = { Privacy, layerNoDeps, layer: layerNoDeps.pipe(Layer.provide(Ffi.layer)) };

// --- [OPERATIONS] ----------------------------------------------------------------------

const toText = (text: string) => text.replaceAll('\0', '\uFFFD');

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnifiedLog };
