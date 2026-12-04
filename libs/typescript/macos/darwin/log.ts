import { Buffer } from 'node:buffer';
import { SystemLog, TelemetryError } from '@rasm/telemetry/system';
import { Array, Effect, Layer, type LogLevel, Option, PlatformError } from 'effect';
import { DarwinFfi } from '#/ffi';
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
        const { _dyld_image_count: imageCount, _dyld_get_image_header: imageHeader, _os_log_impl: logImpl } = native;
        const { segment, section, buffer, argument } = sdk.os_log;
        const handles = yield* Effect.acquireDisposable(Effect.sync(() => new DisposableStack()));
        const literal = Buffer.from(`\0${sdk.os_log.format}\0`);
        const open = (subsystem: string) =>
            Effect.suspend(() => {
                const length = new BigUint64Array(1);
                return Array.findFirst(Array.makeBy(imageCount(), imageHeader), (header) => {
                    const strings = header === 0n ? 0n : native.getsectiondata(header, segment, section, length);
                    const size = Number(length[0] ?? 0n);
                    const at = strings === 0n || size <= 0 ? -1 : ffi.toBuffer(strings, size, false).indexOf(literal);
                    return at === -1 ? Option.none() : Option.some({ dso: header, format: strings + BigInt(at + 1) });
                }).pipe(Effect.fromOption(() => PlatformError.systemError({ _tag: 'NotFound', module: SystemLog.key, method: 'open', syscall: 'getsectiondata', pathOrDescriptor: `${segment},${section}`, description: sdk.os_log.format })));
            }).pipe(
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
                            logImpl(dso, log, type, format, record, buffer.length);
                        };
                    },
                    onFailure: TelemetryError.unavailable(`unified log ${subsystem}`),
                }),
            );
        return { open };
    }),
).pipe(Layer.provide(DarwinFfi.layer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnifiedLog };
