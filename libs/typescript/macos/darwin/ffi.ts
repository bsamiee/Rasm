import { Buffer } from 'node:buffer';
import { getSystemErrorMessage, getSystemErrorName } from 'node:util';
import { systemErrorTag } from '@rasm/process/errno';
import { Array, Context, Effect, Layer, Option, PlatformError, Predicate, Record, Schema, Struct } from 'effect';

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

// --- [SERVICES] ------------------------------------------------------------------------

class DarwinFfi extends Context.Service<DarwinFfi>()('@rasm/darwin/ffi/DarwinFfi', {
    make: Effect.gen(function* () {
        const ffi = yield* Effect.tryPromise({ try: () => import('node:ffi'), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'NotFound', module: DarwinFfi.key, method: 'make', pathOrDescriptor: 'node:ffi', cause }) });
        const { functions: native, lib } = yield* Effect.acquireDisposable(Effect.try({ try: () => ffi.dlopen(null, IMAGE), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', module: DarwinFfi.key, method: 'make', syscall: 'dlopen', cause }) }));
        const errno = () => ffi.getInt32(native.__error());
        const refused = (call: Call, code = errno()) => {
            const name = code > 0 ? getSystemErrorName(-code) : undefined;
            return PlatformError.systemError({ _tag: name === undefined ? 'Unknown' : systemErrorTag(name), ...call, description: name === undefined ? undefined : `${name}: ${getSystemErrorMessage(-code)}` });
        };
        const machRefused = (call: Call, code: number) => PlatformError.systemError({ _tag: 'Unknown', ...call, description: Option.getOrUndefined(Option.map(Option.fromNullOr(ffi.toString(native.mach_error_string(code))), (text) => `${text} (${code})`)) });
        const readers = { i8: ffi.getInt8, u8: ffi.getUint8, i16: ffi.getInt16, u16: ffi.getUint16, i32: ffi.getInt32, u32: ffi.getUint32, i64: ffi.getInt64, u64: ffi.getUint64, f32: ffi.getFloat32, f64: ffi.getFloat64 } as const;
        const Field = Schema.Struct({ offset: Schema.Int, type: Schema.Literals(Struct.keys(readers)) });
        const fields = <const Name extends string>(declared: Record.ReadonlyRecord<Name, unknown>) => Schema.decodeUnknownEffect(Schema.Struct(Record.map(declared, () => Field)))(declared).pipe(Effect.orDie);
        const read = (record: Uint8Array, { offset, type }: typeof Field.Type) => readers[type](ffi.getRawPointer(record), offset);
        return { ffi, lib, native, errno, refused, machRefused, fields, read };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const enumerator = <const Name extends string, Value extends number | string>(group: Record.ReadonlyRecord<Name, Value>, value: Value, call: Call) =>
    Option.match(
        Record.findFirst(group, (member) => member === value),
        {
            onNone: () => PlatformError.systemError({ _tag: 'InvalidData', ...call, description: `${value} names none of ${new Intl.ListFormat(undefined, { type: 'disjunction' }).format(Record.keys(group))}` }),
            onSome: ([name]) => Effect.succeed(name),
        },
    );
const mask = <const Name extends string>(group: Record.ReadonlyRecord<Name, number>, members: readonly (Name | number)[]) => Array.reduce(members, 0, (bits, member) => (bits | (Predicate.isNumber(member) ? member : group[member])) >>> 0);
const flags = <const Name extends string>(group: Record.ReadonlyRecord<Name, number>, bits: number) => {
    const named = Record.keys(Record.filter(group, (flag) => flag !== 0 && (bits & flag) >>> 0 === flag));
    const unnamed = Array.unfold((bits & ~mask(group, named)) >>> 0, (rest) => (rest === 0 ? Option.none() : Option.some([(rest & -rest) >>> 0, (rest & (rest - 1)) >>> 0] as const)));
    return [...named, ...unnamed];
};
const text = (record: Uint8Array, { offset, size }: { readonly offset: number; readonly size: number }) => {
    const characters = Buffer.from(record.buffer, record.byteOffset + offset, size);
    const end = characters.indexOf(0);
    return characters.toString('utf-8', 0, end === -1 ? size : end);
};
const scopedStack = Effect.acquireDisposable(Effect.sync(() => new DisposableStack()));

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Call, DarwinFfi, enumerator, flags, mask, scopedStack, text };
