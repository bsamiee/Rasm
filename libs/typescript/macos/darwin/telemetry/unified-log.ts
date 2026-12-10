import { SystemLog } from '@rasm/telemetry/logs/system';
import { Effect, Function, Layer, type LogLevel, Option, PlatformError, Predicate } from 'effect';
import { Ffi } from '#/ffi';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEVERITIES = { Trace: 0, Debug: 0, Info: 1, Warn: 2, Error: 3, Fatal: 4 } as const satisfies Record<LogLevel.Severity, number>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const UnifiedLog = Effect.gen(function* () {
    const { functions } = yield* Ffi;
    const handles = yield* Ffi.scopedStack;
    return {
        open: (subsystem: string) =>
            Effect.succeed(subsystem).pipe(
                Effect.filterOrFail(
                    (name) => !name.includes('\0'),
                    () => PlatformError.badArgument({ module: SystemLog.key, method: 'open', description: 'subsystem contains NUL byte' }),
                ),
                Effect.filterOrFail(
                    () => !handles.disposed,
                    (name) => PlatformError.systemError({ _tag: 'BadResource', module: SystemLog.key, method: 'open', pathOrDescriptor: name, description: 'unified log closed' }),
                ),
                Effect.map((name) => {
                    const categories = new Map<string, Option.Option<bigint>>();
                    return (category: string, severity: LogLevel.Severity, message: () => string) => {
                        Option.liftPredicate(category, (held) => !handles.disposed && !held.includes('\0')).pipe(
                            Option.flatMap((held) => categories.getOrInsertComputed(held, (tag) => Option.liftPredicate(functions.rasm_log_open(name, tag), Predicate.isTruthy).pipe(Option.map((log) => handles.adopt(log, functions.rasm_log_close))))),
                            Option.filter((log) => !handles.disposed && functions.rasm_log_enabled(log, SEVERITIES[severity]) !== 0),
                            Option.match({
                                onNone: Function.constVoid,
                                onSome: (log) => {
                                    functions.rasm_log_write(log, SEVERITIES[severity], message().replaceAll('\0', '\uFFFD'));
                                },
                            }),
                        );
                    };
                }),
            ),
    };
}).pipe(Layer.effect(SystemLog), Layer.provide(Ffi.layer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnifiedLog };
