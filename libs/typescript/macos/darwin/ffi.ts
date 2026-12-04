import { Buffer } from 'node:buffer';
import { endianness } from 'node:os';
import { getSystemErrorMap } from 'node:util';
import { systemErrorTag } from '@rasm/process/errno';
import { Array, Context, Effect, Layer, Option, PlatformError, Predicate, Record, Result, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Call = Omit<Parameters<typeof PlatformError.systemError>[0], '_tag' | 'description' | 'cause'>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const IMAGE = {
    CFRetain: { arguments: ['pointer'], return: 'pointer' },
    CFRelease: { arguments: ['pointer'] },
    CFGetTypeID: { arguments: ['pointer'], return: 'u64' },
    CFStringGetTypeID: { return: 'u64' },
    CFNumberGetTypeID: { return: 'u64' },
    CFBooleanGetTypeID: { return: 'u64' },
    CFDateGetTypeID: { return: 'u64' },
    CFDataGetTypeID: { return: 'u64' },
    CFArrayGetTypeID: { return: 'u64' },
    CFDictionaryGetTypeID: { return: 'u64' },
    CFURLGetTypeID: { return: 'u64' },
    CFStringCreateWithBytes: { arguments: ['pointer', 'buffer', 'i64', 'u32', 'bool'], return: 'pointer' },
    CFStringCreateExternalRepresentation: { arguments: ['pointer', 'pointer', 'u32', 'u8'], return: 'pointer' },
    CFNumberCreate: { arguments: ['pointer', 'i64', 'pointer'], return: 'pointer' },
    CFNumberCompare: { arguments: ['pointer', 'pointer', 'pointer'], return: 'i64' },
    CFNumberIsFloatType: { arguments: ['pointer'], return: 'bool' },
    CFNumberGetValue: { arguments: ['pointer', 'i64', 'pointer'], return: 'bool' },
    CFBooleanGetValue: { arguments: ['pointer'], return: 'bool' },
    CFDateCreate: { arguments: ['pointer', 'f64'], return: 'pointer' },
    CFDateGetAbsoluteTime: { arguments: ['pointer'], return: 'f64' },
    CFDataCreate: { arguments: ['pointer', 'buffer', 'i64'], return: 'pointer' },
    CFDataGetBytePtr: { arguments: ['pointer'], return: 'pointer' },
    CFDataGetLength: { arguments: ['pointer'], return: 'i64' },
    CFArrayCreate: { arguments: ['pointer', 'buffer', 'i64', 'pointer'], return: 'pointer' },
    CFArrayGetCount: { arguments: ['pointer'], return: 'i64' },
    CFArrayGetValueAtIndex: { arguments: ['pointer', 'i64'], return: 'pointer' },
    CFDictionaryCreate: { arguments: ['pointer', 'buffer', 'buffer', 'i64', 'pointer', 'pointer'], return: 'pointer' },
    CFDictionaryGetCount: { arguments: ['pointer'], return: 'i64' },
    CFDictionaryGetKeysAndValues: { arguments: ['pointer', 'pointer', 'pointer'] },
    CFPropertyListCreateWithData: { arguments: ['pointer', 'pointer', 'u64', 'pointer', 'pointer'], return: 'pointer' },
    CFPropertyListCreateData: { arguments: ['pointer', 'pointer', 'i64', 'u64', 'pointer'], return: 'pointer' },
    CFErrorCopyDescription: { arguments: ['pointer'], return: 'pointer' },
    CFPreferencesCopyAppValue: { arguments: ['pointer', 'pointer'], return: 'pointer' },
    CFPreferencesSetAppValue: { arguments: ['pointer', 'pointer', 'pointer'] },
    CFPreferencesAppSynchronize: { arguments: ['pointer'], return: 'bool' },
    CFURLCreateFromFileSystemRepresentation: { arguments: ['pointer', 'buffer', 'i64', 'bool'], return: 'pointer' },
    CFURLCopyAbsoluteURL: { arguments: ['pointer'], return: 'pointer' },
    CFURLGetString: { arguments: ['pointer'], return: 'pointer' },
    CFURLCopyFileSystemPath: { arguments: ['pointer', 'i64'], return: 'pointer' },
    CFBundleCreate: { arguments: ['pointer', 'pointer'], return: 'pointer' },
    CFBundleGetInfoDictionary: { arguments: ['pointer'], return: 'pointer' },
    CFBundleCopyExecutableURL: { arguments: ['pointer'], return: 'pointer' },
    SecCopyErrorMessageString: { arguments: ['i32', 'pointer'], return: 'pointer' },
    SecCertificateGetTypeID: { return: 'u64' },
    SecCertificateCopyData: { arguments: ['pointer'], return: 'pointer' },
    SecRequirementGetTypeID: { return: 'u64' },
    SecRequirementCreateWithStringAndErrors: { arguments: ['pointer', 'u32', 'buffer', 'buffer'], return: 'i32' },
    SecRequirementCopyString: { arguments: ['pointer', 'u32', 'buffer'], return: 'i32' },
    SecTrustGetTypeID: { return: 'u64' },
    SecTrustCopyCertificateChain: { arguments: ['pointer'], return: 'pointer' },
    SecStaticCodeCreateWithPath: { arguments: ['pointer', 'u32', 'buffer'], return: 'i32' },
    SecCodeCopyGuestWithAttributes: { arguments: ['pointer', 'pointer', 'u32', 'buffer'], return: 'i32' },
    SecCodeCopySigningInformation: { arguments: ['pointer', 'u32', 'buffer'], return: 'i32' },
    SecCodeCheckValidityWithErrors: { arguments: ['pointer', 'u32', 'pointer', 'buffer'], return: 'i32' },
    SecStaticCodeCheckValidityWithErrors: { arguments: ['pointer', 'u32', 'pointer', 'buffer'], return: 'i32' },
    SecItemCopyMatching: { arguments: ['pointer', 'buffer'], return: 'i32' },
    SecItemAdd: { arguments: ['pointer', 'buffer'], return: 'i32' },
    SecItemUpdate: { arguments: ['pointer', 'pointer'], return: 'i32' },
    SecItemDelete: { arguments: ['pointer'], return: 'i32' },
    IOPSCopyPowerSourcesInfo: { return: 'pointer' },
    IOPSCopyPowerSourcesList: { arguments: ['pointer'], return: 'pointer' },
    IOPSGetPowerSourceDescription: { arguments: ['pointer', 'pointer'], return: 'pointer' },
    IOPSGetProvidingPowerSourceType: { arguments: ['pointer'], return: 'pointer' },
    IOPSGetTimeRemainingEstimate: { return: 'f64' },
    IOPSGetBatteryWarningLevel: { return: 'u32' },
    IOPSCopyExternalPowerAdapterDetails: { return: 'pointer' },
    IOCopySystemLoadAdvisoryDetailed: { return: 'pointer' },
    objc_getClass: { arguments: ['string'], return: 'pointer' },
    sel_registerName: { arguments: ['string'], return: 'pointer' },
    objc_msgSend: { arguments: ['pointer', 'pointer'], return: 'pointer' },
    launch_activate_socket: { arguments: ['string', 'pointer', 'pointer'], return: 'i32' },
    free: { arguments: ['pointer'] },
    strdup: { arguments: ['string'], return: 'pointer' },
    dup: { arguments: ['i32'], return: 'i32' },
    os_log_create: { arguments: ['string', 'string'], return: 'pointer' },
    os_log_type_enabled: { arguments: ['pointer', 'u8'], return: 'bool' },
    os_release: { arguments: ['pointer'] },
    _os_log_impl: { arguments: ['pointer', 'pointer', 'u8', 'pointer', 'buffer', 'u32'] },
    _dyld_image_count: { return: 'u32' },
    _dyld_get_image_header: { arguments: ['u32'], return: 'pointer' },
    getsectiondata: { arguments: ['pointer', 'string', 'string', 'buffer'], return: 'pointer' },
    notify_post: { arguments: ['string'], return: 'u32' },
    notify_register_check: { arguments: ['string', 'buffer'], return: 'u32' },
    notify_register_file_descriptor: { arguments: ['string', 'buffer', 'i32', 'buffer'], return: 'u32' },
    notify_check: { arguments: ['i32', 'buffer'], return: 'u32' },
    notify_get_state: { arguments: ['i32', 'buffer'], return: 'u32' },
    notify_set_state: { arguments: ['i32', 'u64'], return: 'u32' },
    notify_cancel: { arguments: ['i32'], return: 'u32' },
    dispatch_get_global_queue: { arguments: ['i64', 'u64'], return: 'pointer' },
    dispatch_source_create: { arguments: ['pointer', 'u64', 'u64', 'pointer'], return: 'pointer' },
    dispatch_set_context: { arguments: ['pointer', 'pointer'] },
    dispatch_set_finalizer_f: { arguments: ['pointer', 'pointer'] },
    dispatch_source_set_event_handler_f: { arguments: ['pointer', 'pointer'] },
    dispatch_activate: { arguments: ['pointer'] },
    dispatch_source_cancel: { arguments: ['pointer'] },
    dispatch_release: { arguments: ['pointer'] },
    sysctl: { arguments: ['pointer', 'u32', 'pointer', 'pointer', 'pointer', 'u64'], return: 'i32' },
    sysctlbyname: { arguments: ['string', 'pointer', 'pointer', 'pointer', 'u64'], return: 'i32' },
    __error: { return: 'pointer' },
    strerror: { arguments: ['i32'], return: 'pointer' },
    mach_host_self: { return: 'u32' },
    mach_port_deallocate: { arguments: ['u32', 'u32'], return: 'i32' },
    mach_timebase_info: { arguments: ['buffer'], return: 'i32' },
    host_statistics64: { arguments: ['u32', 'i32', 'buffer', 'buffer'], return: 'i32' },
    task_name_for_pid: { arguments: ['u32', 'i32', 'buffer'], return: 'i32' },
    task_info: { arguments: ['u32', 'u32', 'buffer', 'buffer'], return: 'i32' },
    mach_error_string: { arguments: ['i32'], return: 'pointer' },
    macho_arch_name_for_cpu_type: { arguments: ['i32', 'i32'], return: 'pointer' },
    proc_listallpids: { arguments: ['buffer', 'i32'], return: 'i32' },
    proc_pidinfo: { arguments: ['i32', 'i32', 'u64', 'buffer', 'i32'], return: 'i32' },
    proc_pidpath: { arguments: ['i32', 'buffer', 'u32'], return: 'i32' },
    proc_pid_rusage: { arguments: ['i32', 'i32', 'buffer'], return: 'i32' },
} as const;
const LITTLE_ENDIAN = endianness() === 'LE';
const READERS = {
    i8: (view, offset) => view.getInt8(offset),
    u8: (view, offset) => view.getUint8(offset),
    i16: (view, offset) => view.getInt16(offset, LITTLE_ENDIAN),
    u16: (view, offset) => view.getUint16(offset, LITTLE_ENDIAN),
    i32: (view, offset) => view.getInt32(offset, LITTLE_ENDIAN),
    u32: (view, offset) => view.getUint32(offset, LITTLE_ENDIAN),
    i64: (view, offset) => view.getBigInt64(offset, LITTLE_ENDIAN),
    u64: (view, offset) => view.getBigUint64(offset, LITTLE_ENDIAN),
    f32: (view, offset) => view.getFloat32(offset, LITTLE_ENDIAN),
    f64: (view, offset) => view.getFloat64(offset, LITTLE_ENDIAN),
} satisfies Record.ReadonlyRecord<string, (view: DataView, offset: number) => number | bigint>;
const DISJUNCTION = new Intl.ListFormat(undefined, { type: 'disjunction' });

// --- [MODELS] --------------------------------------------------------------------------

const Field = Schema.Struct({ offset: Schema.Int, type: Schema.Literals(Struct.keys(READERS)) });

// --- [SERVICES] ------------------------------------------------------------------------

class DarwinFfi extends Context.Service<DarwinFfi>()('@rasm/darwin/ffi/DarwinFfi', {
    make: Effect.gen(function* () {
        const ffi = yield* Effect.tryPromise({ try: () => import('node:ffi'), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'NotFound', module: DarwinFfi.key, method: 'make', pathOrDescriptor: 'node:ffi', cause }) });
        const { functions: native, lib } = yield* Effect.acquireDisposable(Effect.try({ try: () => ffi.dlopen(null, IMAGE), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', module: DarwinFfi.key, method: 'make', syscall: 'dlopen', cause }) }));
        const names = getSystemErrorMap();
        const errno = () => ffi.getInt32(native.__error());
        const refused = (call: Call, code = errno()) => {
            const [name] = names.get(-code) ?? [];
            return PlatformError.systemError({ _tag: name === undefined ? 'Unknown' : systemErrorTag(name), ...call, description: `${ffi.toString(native.strerror(code))} (${name ?? code})` });
        };
        const machRefused = (call: Call, code: number) => PlatformError.systemError({ _tag: 'Unknown', ...call, description: `${ffi.toString(native.mach_error_string(code))} (${code})` });
        return { ffi, lib, native, errno, refused, machRefused };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decoder = <const Name extends string>(fields: Record.ReadonlyRecord<Name, unknown>) =>
    Schema.decodeUnknownEffect(Schema.Record(Schema.Literals(Record.keys(fields)), Field))(fields).pipe(
        Effect.orDie,
        Effect.map((layout) => (record: Uint8Array) => {
            const view = new DataView(record.buffer, record.byteOffset, record.byteLength);
            return Record.map(layout, ({ offset, type }) => READERS[type](view, offset));
        }),
    );
const enumerator = <const Name extends string, Value extends number | string>(group: Record.ReadonlyRecord<Name, Value>, value: Value, call: Call): Effect.Effect<Name, PlatformError.PlatformError> =>
    Option.match(
        Record.findFirst(group, (member) => member === value),
        {
            onNone: () => PlatformError.systemError({ _tag: 'InvalidData', ...call, description: `${value} names none of ${DISJUNCTION.format(Record.keys(group))}` }),
            onSome: ([name]) => Effect.succeed(name),
        },
    );
const mask = <const Name extends string>(group: Record.ReadonlyRecord<Name, number>, members: readonly (Name | number)[]) => Array.reduce(members, 0, (bits, member) => (bits | (Predicate.isNumber(member) ? member : group[member])) >>> 0);
const flags = <const Name extends string>(group: Record.ReadonlyRecord<Name, number>, bits: number | bigint) => {
    const value = Predicate.isBigInt(bits) ? BigInt.asUintN(64, bits) : BigInt(bits < 0 ? bits >>> 0 : bits);
    const named = Array.filterMap(Record.toEntries(group), ([name, flag]) => (flag !== 0 && (value & BigInt(flag)) === BigInt(flag) ? Result.succeed(name) : Result.failVoid));
    const unnamed = Array.unfold(value & ~BigInt(mask(group, named)), (rest) => (rest === 0n ? Option.none() : Option.some([Number(rest & -rest), rest & (rest - 1n)] as const)));
    return [...named, ...unnamed];
};
const text = (record: Uint8Array, { offset, size }: { readonly offset: number; readonly size: number }) => {
    const characters = Buffer.from(record.buffer, record.byteOffset + offset, size);
    const end = characters.indexOf(0);
    return characters.toString('utf-8', 0, end === -1 ? size : end);
};
const scopedStack = Effect.acquireDisposable(Effect.sync(() => new DisposableStack()));

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Call, DarwinFfi, decoder, enumerator, flags, mask, scopedStack, text };
