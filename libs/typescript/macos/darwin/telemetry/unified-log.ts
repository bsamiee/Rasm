import { SystemLog } from '@rasm/telemetry/logs/system';
import { Effect, Layer, type LogLevel, Option, PlatformError, Predicate } from 'effect';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [VALUES] --------------------------------------------------------------------------

const { OS_LOG_TYPE_DEBUG, OS_LOG_TYPE_INFO, OS_LOG_TYPE_DEFAULT, OS_LOG_TYPE_ERROR, OS_LOG_TYPE_FAULT } = sdk.constants;
const { darwin_unified_log_privacy_private } = sdk.enumerations.darwin_unified_log_privacy;
const SEVERITIES = { Trace: OS_LOG_TYPE_DEBUG, Debug: OS_LOG_TYPE_DEBUG, Info: OS_LOG_TYPE_INFO, Warn: OS_LOG_TYPE_DEFAULT, Error: OS_LOG_TYPE_ERROR, Fatal: OS_LOG_TYPE_FAULT, All: undefined, None: undefined } satisfies Record<LogLevel.LogLevel, number | undefined>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const make = Effect.gen(function* () {
    const { darwin_unified_log_open: open, darwin_unified_log_close: close, darwin_unified_log_is_enabled: enabled, darwin_unified_log_write: write } = (yield* Ffi).functions;
    const handles = yield* Ffi.scopedStack;
    return {
        open: Effect.fnUntraced(function* (subsystem: string) {
            yield* Option.liftPredicate(subsystem, (text) => !text.includes('\0')).pipe(Effect.fromOption(() => PlatformError.badArgument({ module: SystemLog.key, method: 'open', description: 'subsystem contains NUL byte' })));
            yield* Effect.fail(PlatformError.systemError({ _tag: 'BadResource', module: SystemLog.key, method: 'open', pathOrDescriptor: subsystem, description: 'unified log closed' })).pipe(Effect.when(Effect.sync(() => handles.disposed)));
            const categories = new Map<string, Option.Option<bigint>>();
            return (category: string, severity: LogLevel.LogLevel, message: () => string) => {
                Option.toArray(
                    Option.all([
                        Option.fromUndefinedOr(SEVERITIES[severity]),
                        Option.liftPredicate(category, (held) => !handles.disposed && !held.includes('\0')).pipe(Option.flatMap((held) => categories.getOrInsertComputed(held, () => Option.liftPredicate(open(subsystem, held), Predicate.isTruthy).pipe(Option.map((opened) => handles.adopt(opened, close)))))),
                    ]),
                )
                    .filter(([type, log]) => enabled(log, type) !== 0)
                    .forEach(([type, log]) => {
                        write(log, type, message().replaceAll('\0', '\uFFFD'), darwin_unified_log_privacy_private);
                    });
            };
        }),
    };
});

const UnifiedLog = { layer: Layer.effect(SystemLog, make).pipe(Layer.provide(Ffi.layer)) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnifiedLog };
