import { SystemLog } from '@rasm/telemetry/logs/system';
import { Effect, Layer, type LogLevel, Option, PlatformError, Predicate } from 'effect';
import { Ffi } from '#/ffi';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEVERITIES = { Trace: 0, Debug: 0, Info: 1, Warn: 2, Error: 3, Fatal: 4 } as const satisfies Record<LogLevel.Severity, number>;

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
                const log = categories.getOrInsertComputed(category, () => Option.map(Option.liftPredicate(functions.rasm_log_open(subsystem, category), Predicate.isTruthy), (opened) => handles.adopt(opened, functions.rasm_log_close)));
                if (Option.isSome(log) && functions.rasm_log_enabled(log.value, SEVERITIES[severity]) !== 0) {
                    functions.rasm_log_write(log.value, SEVERITIES[severity], message().replaceAll('\0', '\uFFFD'));
                }
            };
        }),
    };
}).pipe(Layer.effect(SystemLog), Layer.provide(Ffi.layer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnifiedLog };
