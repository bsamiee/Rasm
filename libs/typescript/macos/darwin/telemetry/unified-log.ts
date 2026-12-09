import { Buffer } from 'node:buffer';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { Array, Effect, Function, Layer, type LogLevel, Option, PlatformError } from 'effect';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [COMPOSITION] ---------------------------------------------------------------------

const UnifiedLog = Effect.gen(function* () {
    const { ffi, functions } = yield* Ffi;
    const { _dyld_image_count, _dyld_get_image_header, _os_log_impl } = functions;
    const handles = yield* Ffi.scopedStack;
    const { segment, section, format, argument, buffer } = sdk.os_log;
    const header = Buffer.from(buffer);
    const literal = Buffer.from(`${format}\0`);
    const length = new BigUint64Array(1);
    const types = { Trace: sdk.constants.OS_LOG_TYPE_DEBUG, Debug: sdk.constants.OS_LOG_TYPE_DEBUG, Info: sdk.constants.OS_LOG_TYPE_INFO, Warn: sdk.constants.OS_LOG_TYPE_DEFAULT, Error: sdk.constants.OS_LOG_TYPE_ERROR, Fatal: sdk.constants.OS_LOG_TYPE_FAULT } satisfies Record<LogLevel.Severity, number>;
    const site = Option.map(
        Option.fromUndefinedOr(
            Array.allocate(_dyld_image_count())
                .keys()
                .map((index) => _dyld_get_image_header(index))
                .filter((dso) => dso !== 0n)
                .map((dso) => ({ dso, strings: functions.getsectiondata(dso, segment, section, length), size: Number(length[0] ?? 0n) }))
                .filter(({ strings, size }) => strings !== 0n && size >= literal.length)
                .map(({ dso, strings, size }) => ({ dso, strings, offset: ffi.toBuffer(strings, size, false).indexOf(literal) }))
                .find(({ offset }) => offset !== -1),
        ),
        ({ dso, strings, offset }) => ({ dso, format: strings + BigInt(offset) }),
    );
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
                Effect.flatMap((name) => Effect.fromOption(site, () => PlatformError.systemError({ _tag: 'NotFound', module: SystemLog.key, method: 'open', pathOrDescriptor: name, description: `no loaded image holds ${format} in ${segment},${section}` }))),
                Effect.map((found) => {
                    const categories = new Map<string, bigint>();
                    return (category: string, severity: LogLevel.Severity, message: () => string) => {
                        Option.liftPredicate(category, (name) => !handles.disposed && !name.includes('\0')).pipe(
                            Option.map((name) => categories.getOrInsertComputed(name, (held) => handles.adopt(functions.os_log_create(subsystem, held), functions.os_release))),
                            Option.filter((log) => functions.os_log_type_enabled(log, types[severity]) !== 0),
                            Option.map((log) => ({ log, record: Buffer.concat([header, Buffer.from(`${message().replaceAll('\0', '\uFFFD')}\0`, 'utf-8')]) })),
                            Option.filter(() => !handles.disposed),
                            Option.match({
                                onNone: Function.constVoid,
                                onSome: ({ log, record }) => {
                                    const pointer = ffi.getRawPointer(record);
                                    ffi.setUint64(pointer, argument, pointer + BigInt(header.length));
                                    _os_log_impl(found.dso, log, types[severity], found.format, record, header.length);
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
