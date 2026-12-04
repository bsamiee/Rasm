import { Buffer } from 'node:buffer';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { Effect, Iterable, Layer, type LogLevel, Option, PlatformError } from 'effect';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type FfiService = Ffi['Service'];
interface FormatSite {
    readonly dso: bigint;
    readonly format: bigint;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOG_TYPES = {
    Trace: sdk.constants.OS_LOG_TYPE_DEBUG,
    Debug: sdk.constants.OS_LOG_TYPE_DEBUG,
    Info: sdk.constants.OS_LOG_TYPE_INFO,
    Warn: sdk.constants.OS_LOG_TYPE_ERROR,
    Error: sdk.constants.OS_LOG_TYPE_ERROR,
    Fatal: sdk.constants.OS_LOG_TYPE_FAULT,
} as const satisfies Record<LogLevel.Severity, number>;
const FORMAT_BUFFER = Buffer.from(sdk.os_log.buffer);
const FORMAT_LITERAL = Buffer.from(`${sdk.os_log.format}\0`);

// --- [OPERATIONS] ----------------------------------------------------------------------

const findFormatSite = ({ ffi, native }: FfiService): Option.Option<FormatSite> => {
    const { _dyld_image_count: imageCount, _dyld_get_image_header: imageHeader, getsectiondata } = native;
    const count = imageCount();
    if (count === 0) {
        return Option.none();
    }
    const { segment, section } = sdk.os_log;
    const length = new BigUint64Array(1);
    return Iterable.findFirst(Iterable.range(0, count - 1), (index) => {
        const dso = imageHeader(index);
        const strings = dso === 0n ? 0n : getsectiondata(dso, segment, section, length);
        const [size = 0n] = length;
        const offset = strings === 0n || size < BigInt(FORMAT_LITERAL.length) ? -1 : ffi.toBuffer(strings, Number(size), false).indexOf(FORMAT_LITERAL);
        return offset === -1 ? Option.none() : Option.some({ dso, format: strings + BigInt(offset) });
    });
};

const resolveCategory = (native: FfiService['native'], handles: DisposableStack, categories: Map<string, bigint>, subsystem: string, category: string): bigint => {
    if (handles.disposed) {
        return 0n;
    }
    const handle = categories.get(category);
    if (handle !== undefined) {
        return handle;
    }
    if (category.includes('\0')) {
        return 0n;
    }
    const log = native.os_log_create(subsystem, category);
    if (log === 0n) {
        return 0n;
    }
    categories.set(category, handles.adopt(log, native.os_release));
    return log;
};

const makeWriter = ({ ffi, native }: FfiService, handles: DisposableStack, site: FormatSite, subsystem: string) => {
    const { _os_log_impl: logImpl } = native;
    const categories = new Map<string, bigint>();
    handles.defer(() => {
        categories.clear();
    });
    return (category: string, severity: LogLevel.Severity, message: () => string) => {
        const log = resolveCategory(native, handles, categories, subsystem, category);
        if (log === 0n) {
            return;
        }
        const type = LOG_TYPES[severity];
        if (native.os_log_type_enabled(log, type) === 0) {
            return;
        }
        const text = message().replaceAll('\0', '\uFFFD');
        if (handles.disposed) {
            return;
        }
        const size = Buffer.byteLength(text, 'utf-8');
        const record = Buffer.allocUnsafe(FORMAT_BUFFER.length + size + 1);
        FORMAT_BUFFER.copy(record, 0);
        record.write(text, FORMAT_BUFFER.length, size, 'utf-8');
        record[FORMAT_BUFFER.length + size] = 0;
        const pointer = ffi.getRawPointer(record);
        ffi.setUint64(pointer, sdk.os_log.argument, pointer + BigInt(FORMAT_BUFFER.length));
        logImpl(site.dso, log, type, site.format, record, FORMAT_BUFFER.length);
    };
};

const openSubsystem = (bindings: FfiService, handles: DisposableStack, formatSite: Option.Option<FormatSite>) =>
    Effect.fnUntraced(function* (subsystem: string) {
        if (subsystem.includes('\0')) {
            return yield* PlatformError.badArgument({ module: SystemLog.key, method: 'open', description: 'subsystem contains NUL byte' });
        }
        if (handles.disposed) {
            return yield* PlatformError.systemError({ _tag: 'BadResource', module: SystemLog.key, method: 'open', pathOrDescriptor: subsystem, description: 'unified log closed' });
        }
        const site = yield* Effect.fromOption(formatSite, () => PlatformError.systemError({ _tag: 'NotFound', module: SystemLog.key, method: 'open', pathOrDescriptor: subsystem, description: `no loaded image holds ${sdk.os_log.format} in ${sdk.os_log.segment},${sdk.os_log.section}` }));
        return makeWriter(bindings, handles, site, subsystem);
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const UnifiedLog = Layer.effect(
    SystemLog,
    Effect.gen(function* () {
        const bindings = yield* Ffi;
        const handles = yield* Effect.acquireDisposable(Effect.sync(() => new DisposableStack()));
        const formatSite = findFormatSite(bindings);
        return { open: openSubsystem(bindings, handles, formatSite) };
    }),
).pipe(Layer.provide(Ffi.layer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnifiedLog };
