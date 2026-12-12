import { SystemLog } from '@rasm/telemetry/logs/system';
import { Effect, Layer, type LogLevel, Option, PlatformError, Predicate } from 'effect';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { OS_LOG_TYPE_DEBUG, OS_LOG_TYPE_INFO, OS_LOG_TYPE_DEFAULT, OS_LOG_TYPE_ERROR, OS_LOG_TYPE_FAULT } = sdk.constants;
const { darwin_unified_log_privacy_private } = sdk.enumerations.darwin_unified_log_privacy;
const SEVERITIES = { Trace: OS_LOG_TYPE_DEBUG, Debug: OS_LOG_TYPE_DEBUG, Info: OS_LOG_TYPE_INFO, Warn: OS_LOG_TYPE_DEFAULT, Error: OS_LOG_TYPE_ERROR, Fatal: OS_LOG_TYPE_FAULT } satisfies Record<LogLevel.Severity, number>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const UnifiedLog = Effect.gen(function* () {
    const { functions } = yield* Ffi;
    const handles = yield* Ffi.scopedStack;
    return {
        open: Effect.fnUntraced(function* (subsystem: string) {
            if (subsystem.includes('\0')) {
                return yield* PlatformError.badArgument({ module: SystemLog.key, method: 'open', description: 'subsystem contains NUL byte' });
            }
            if (handles.disposed) {
                return yield* PlatformError.systemError({ _tag: 'BadResource', module: SystemLog.key, method: 'open', pathOrDescriptor: subsystem, description: 'unified log closed' });
            }
            const categories = new Map<string, Option.Option<bigint>>();
            return (category: string, severity: LogLevel.Severity, message: () => string) => {
                if (handles.disposed || category.includes('\0')) {
                    return;
                }
                const log = categories.getOrInsertComputed(category, () => Option.map(Option.liftPredicate(functions.darwin_unified_log_open(subsystem, category), Predicate.isTruthy), (opened) => handles.adopt(opened, functions.darwin_unified_log_close)));
                if (Option.isSome(log) && functions.darwin_unified_log_is_enabled(log.value, SEVERITIES[severity]) !== 0) {
                    functions.darwin_unified_log_write(log.value, SEVERITIES[severity], message().replaceAll('\0', '\uFFFD'), darwin_unified_log_privacy_private);
                }
            };
        }),
    };
}).pipe(Layer.effect(SystemLog), Layer.provide(Ffi.layer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnifiedLog };
