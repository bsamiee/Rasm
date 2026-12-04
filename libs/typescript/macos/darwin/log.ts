import { Buffer } from 'node:buffer';
import { SystemLog } from '@rasm/telemetry/system-log';
import { Effect, Iterable, Layer, type LogLevel, Option, PlatformError } from 'effect';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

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
        const { ffi, native } = yield* Ffi;
        const { _dyld_image_count, _dyld_get_image_header, _os_log_impl } = native;
        const { segment, section, argument } = sdk.os_log;
        const buffer = Buffer.from(sdk.os_log.buffer);
        const handles = yield* Effect.acquireDisposable(Effect.sync(() => new DisposableStack()));
        const isDisposed = () => handles.disposed;
        const literal = Buffer.from(`${sdk.os_log.format}\0`);
        const length = new BigUint64Array(1);
        const count = _dyld_image_count();
        const located =
            count === 0
                ? Option.none()
                : Iterable.findFirst(Iterable.range(0, count - 1), (index) => {
                      const dso = _dyld_get_image_header(index);
                      const strings = dso === 0n ? 0n : native.getsectiondata(dso, segment, section, length);
                      const [size = 0n] = length;
                      const at = strings === 0n || size < BigInt(literal.length) ? -1 : ffi.toBuffer(strings, Number(size), false).indexOf(literal);
                      return at === -1 ? Option.none() : Option.some({ dso, format: strings + BigInt(at) });
                  });
        return {
            open: Effect.fnUntraced(function* (subsystem: string) {
                if (subsystem.includes('\0')) {
                    return yield* PlatformError.badArgument({ module: SystemLog.key, method: 'open', description: 'subsystem contains NUL byte' });
                }
                if (isDisposed()) {
                    return yield* PlatformError.systemError({ _tag: 'BadResource', module: SystemLog.key, method: 'open', pathOrDescriptor: subsystem, description: 'unified log closed' });
                }
                const { dso, format } = yield* Effect.fromOption(located, () => PlatformError.systemError({ _tag: 'NotFound', module: SystemLog.key, method: 'open', pathOrDescriptor: subsystem, description: `no loaded image holds ${sdk.os_log.format} in ${segment},${section}` }));
                const categories = new Map<string, bigint>();
                handles.defer(() => {
                    categories.clear();
                });
                return (category: string, severity: LogLevel.Severity, message: () => string) => {
                    if (isDisposed() || category.includes('\0')) {
                        return;
                    }
                    const cached = categories.get(category);
                    const log = cached ?? native.os_log_create(subsystem, category);
                    if (log === 0n) {
                        return;
                    }
                    if (cached === undefined) {
                        categories.set(category, handles.adopt(log, native.os_release));
                    }
                    const type = LOG_TYPES[severity];
                    if (native.os_log_type_enabled(log, type) === 0) {
                        return;
                    }
                    const text = message().replaceAll('\0', '\uFFFD');
                    if (isDisposed()) {
                        return;
                    }
                    const size = Buffer.byteLength(text, 'utf-8');
                    const record = Buffer.allocUnsafe(buffer.length + size + 1);
                    buffer.copy(record, 0);
                    record.write(text, buffer.length, size, 'utf-8');
                    record[buffer.length + size] = 0;
                    const at = ffi.getRawPointer(record);
                    ffi.setUint64(at, argument, at + BigInt(buffer.length));
                    _os_log_impl(dso, log, type, format, record, buffer.length);
                };
            }),
        };
    }),
).pipe(Layer.provide(Ffi.layer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnifiedLog };
