import { Buffer } from 'node:buffer';
import { SystemLog, TelemetryError } from '@rasm/telemetry/system';
import { Array, Cause, Effect, Layer, type LogLevel, Option } from 'effect';
import { DarwinFfi, scopedStack } from '#/ffi';
import sdk from '#/sdk.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOG_TYPES = {
    Trace: sdk.constants.OS_LOG_TYPE_DEBUG,
    Debug: sdk.constants.OS_LOG_TYPE_DEBUG,
    Info: sdk.constants.OS_LOG_TYPE_INFO,
    Warn: sdk.constants.OS_LOG_TYPE_ERROR,
    Error: sdk.constants.OS_LOG_TYPE_ERROR,
    Fatal: sdk.constants.OS_LOG_TYPE_FAULT,
} as const satisfies Record<LogLevel.Severity, number>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const UnifiedLog = Layer.effect(
    SystemLog,
    Effect.gen(function* () {
        const { ffi, native } = yield* DarwinFfi;
        const { _dyld_image_count, _dyld_get_image_header, _os_log_impl } = native;
        const { segment, section, buffer, argument } = sdk.os_log;
        const handles = yield* scopedStack;
        const literal = Buffer.from(`${sdk.os_log.format}\0`);
        const length = new BigUint64Array(1);
        const located = Array.findFirst(Array.makeBy(_dyld_image_count(), _dyld_get_image_header), (dso) => {
            const strings = dso === 0n ? 0n : native.getsectiondata(dso, segment, section, length);
            const at = strings === 0n ? -1 : ffi.toBuffer(strings, Number(length[0]), false).indexOf(literal);
            return at === -1 ? Option.none() : Option.some({ dso, format: strings + BigInt(at) });
        });
        return {
            open: (subsystem: string) =>
                Effect.fromOption(located, () => new Cause.NoSuchElementError(`no loaded image holds ${sdk.os_log.format} in ${segment},${section}`)).pipe(
                    Effect.mapBoth({
                        onSuccess: ({ dso, format }) => {
                            const categories = new Map<string, bigint>();
                            return (category: string, severity: LogLevel.Severity, message: () => string) => {
                                if (handles.disposed) {
                                    return;
                                }
                                const log = categories.getOrInsertComputed(category, (named) => handles.adopt(native.os_log_create(subsystem, named), native.os_release));
                                const type = LOG_TYPES[severity];
                                if (native.os_log_type_enabled(log, type) === 0) {
                                    return;
                                }
                                const content = message();
                                const record = Buffer.alloc(buffer.length + Buffer.byteLength(content) + 1);
                                record.set(buffer);
                                record.write(content, buffer.length);
                                const at = ffi.getRawPointer(record);
                                ffi.setUint64(at, argument, at + BigInt(buffer.length));
                                _os_log_impl(dso, log, type, format, record, buffer.length);
                            };
                        },
                        onFailure: TelemetryError.unavailable(`unified log ${subsystem}`),
                    }),
                ),
        };
    }),
).pipe(Layer.provide(DarwinFfi.layer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnifiedLog };
