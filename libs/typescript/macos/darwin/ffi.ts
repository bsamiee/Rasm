import { getSystemErrorMessage, getSystemErrorName } from 'node:util';
import { systemErrorTag } from '@rasm/process/errno';
import { Context, Effect, Layer, Option, PlatformError } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Call = Omit<Parameters<typeof PlatformError.systemError>[0], '_tag' | 'description' | 'cause'>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const IMAGE = {
    CFRelease: { arguments: ['pointer'] },
    CFGetTypeID: { arguments: ['pointer'], return: 'u64' },
    CFStringGetTypeID: { return: 'u64' },
    CFNumberGetTypeID: { return: 'u64' },
    CFBooleanGetTypeID: { return: 'u64' },
    CFDateGetTypeID: { return: 'u64' },
    CFDataGetTypeID: { return: 'u64' },
    CFArrayGetTypeID: { return: 'u64' },
    CFDictionaryGetTypeID: { return: 'u64' },
    CFStringCreateWithCString: { arguments: ['pointer', 'string', 'u32'], return: 'pointer' },
    CFStringCreateExternalRepresentation: { arguments: ['pointer', 'pointer', 'u32', 'u8'], return: 'pointer' },
    CFNumberCreate: { arguments: ['pointer', 'i64', 'pointer'], return: 'pointer' },
    CFNumberCompare: { arguments: ['pointer', 'pointer', 'pointer'], return: 'i64' },
    CFNumberIsFloatType: { arguments: ['pointer'], return: 'bool' },
    CFNumberGetValue: { arguments: ['pointer', 'i64', 'pointer'], return: 'bool' },
    CFBooleanGetValue: { arguments: ['pointer'], return: 'bool' },
    CFDateGetAbsoluteTime: { arguments: ['pointer'], return: 'f64' },
    CFDataCreate: { arguments: ['pointer', 'buffer', 'i64'], return: 'pointer' },
    CFDataGetBytePtr: { arguments: ['pointer'], return: 'pointer' },
    CFDataGetLength: { arguments: ['pointer'], return: 'i64' },
    CFArrayGetCount: { arguments: ['pointer'], return: 'i64' },
    CFArrayGetValueAtIndex: { arguments: ['pointer', 'i64'], return: 'pointer' },
    CFDictionaryGetCount: { arguments: ['pointer'], return: 'i64' },
    CFDictionaryGetKeysAndValues: { arguments: ['pointer', 'pointer', 'pointer'] },
    CFPropertyListCreateWithData: { arguments: ['pointer', 'pointer', 'u64', 'pointer', 'pointer'], return: 'pointer' },
    CFErrorCopyDescription: { arguments: ['pointer'], return: 'pointer' },
    CFPreferencesCopyAppValue: { arguments: ['pointer', 'pointer'], return: 'pointer' },
    CFURLCreateFromFileSystemRepresentation: { arguments: ['pointer', 'buffer', 'i64', 'bool'], return: 'pointer' },
    CFURLCopyAbsoluteURL: { arguments: ['pointer'], return: 'pointer' },
    CFURLCopyFileSystemPath: { arguments: ['pointer', 'i64'], return: 'pointer' },
    CFBundleCreate: { arguments: ['pointer', 'pointer'], return: 'pointer' },
    CFBundleGetInfoDictionary: { arguments: ['pointer'], return: 'pointer' },
    CFBundleCopyExecutableURL: { arguments: ['pointer'], return: 'pointer' },
    launch_activate_socket: { arguments: ['string', 'pointer', 'pointer'], return: 'i32' },
    free: { arguments: ['pointer'] },
    os_log_create: { arguments: ['string', 'string'], return: 'pointer' },
    os_log_type_enabled: { arguments: ['pointer', 'u8'], return: 'bool' },
    os_release: { arguments: ['pointer'] },
    _os_log_impl: { arguments: ['pointer', 'pointer', 'u8', 'pointer', 'buffer', 'u32'] },
    _dyld_image_count: { return: 'u32' },
    _dyld_get_image_header: { arguments: ['u32'], return: 'pointer' },
    getsectiondata: { arguments: ['pointer', 'string', 'string', 'buffer'], return: 'pointer' },
    sysctl: { arguments: ['pointer', 'u32', 'pointer', 'pointer', 'pointer', 'u64'], return: 'i32' },
    __error: { return: 'pointer' },
    mach_host_self: { return: 'u32' },
    mach_port_deallocate: { arguments: ['u32', 'u32'], return: 'i32' },
    host_statistics64: { arguments: ['u32', 'i32', 'buffer', 'buffer'], return: 'i32' },
    mach_error_string: { arguments: ['i32'], return: 'pointer' },
    proc_pidinfo: { arguments: ['i32', 'i32', 'u64', 'buffer', 'i32'], return: 'i32' },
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
        return { ffi, lib, native, errno, refused, machRefused };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DarwinFfi };
