import { Buffer } from 'node:buffer';
import type { DynamicLibrary, FunctionSignature, WrappedFunctionFromSignature } from 'node:ffi';
import { constants, endianness } from 'node:os';
import { getSystemErrorMap } from 'node:util';
import { isDataView } from 'node:util/types';
import { classifyErrno } from '@rasm/process/errno';
import { Array, Context, Effect, Layer, Option, PlatformError, Record, Result, Struct } from 'effect';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type Call = Omit<Parameters<typeof PlatformError.systemError>[0], '_tag' | 'description' | 'cause'>;
type Field = { readonly offset: number; readonly type: keyof typeof READERS } | { readonly offset: number; readonly type: 'cstring'; readonly size: number };
interface Read extends Struct.Lambda {
    (field: Field): number | bigint | string;
    readonly '~lambda.out': Extract<this['~lambda.in'], Field>['type'] extends 'cstring' ? string : ReturnType<(typeof READERS)[Exclude<Extract<this['~lambda.in'], Field>['type'], 'cstring'>]>;
}
type Method = typeof sdk.methods extends Readonly<Record<string, infer Entry>> ? Entry : never;
interface Send extends Struct.Lambda {
    (method: Method): (...args: readonly unknown[]) => unknown;
    readonly '~lambda.out': WrappedFunctionFromSignature<Extract<this['~lambda.in'], Method>['signature']> extends (receiver: infer Receiver, selector: never, ...rest: infer Rest) => infer Output
        ? Extract<this['~lambda.in'], Method> extends { readonly receiver: string }
            ? (...rest: Rest) => Output
            : (receiver: Receiver, ...rest: Rest) => Output
        : never;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const LITTLE_ENDIAN = endianness() === 'LE';
const SCALAR_SIZES = { i8: 1, u8: 1, i16: 2, u16: 2, i32: 4, u32: 4, i64: 8, u64: 8, f32: 4, f64: 8 } as const;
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
const ERRNO_NAMES: ReadonlyMap<number, string> = new Map([
    ...getSystemErrorMap()
        .entries()
        .filter(([code]) => code < 0)
        .map(([code, [name]]) => [-code, name] as const),
    ...Record.toEntries(constants.errno).map(([name, code]) => [code, name] as const),
]);
const KERN_RETURN_NAMES: ReadonlyMap<number, keyof typeof sdk.enumerations.kern_return_t> = new Map(Record.toEntries(sdk.enumerations.kern_return_t).map(([name, value]) => [value, name] as const));
const MACH_TAGS: ReadonlyMap<number, PlatformError.SystemErrorTag> = new Map([
    [sdk.enumerations.kern_return_t.KERN_NO_ACCESS, 'PermissionDenied'],
    [sdk.enumerations.kern_return_t.KERN_DENIED, 'PermissionDenied'],
    [sdk.enumerations.kern_return_t.KERN_PROTECTION_FAILURE, 'PermissionDenied'],
    [sdk.enumerations.kern_return_t.KERN_NOT_FOUND, 'NotFound'],
    [sdk.enumerations.kern_return_t.KERN_OPERATION_TIMED_OUT, 'TimedOut'],
]);
const SECURITY_TAGS: ReadonlyMap<number, PlatformError.SystemErrorTag> = new Map([
    [sdk.constants.errSecItemNotFound, 'NotFound'],
    [sdk.constants.errSecCSStaticCodeNotFound, 'NotFound'],
    [sdk.constants.errSecCSNoSuchCode, 'NotFound'],
    [sdk.constants.errSecDuplicateItem, 'AlreadyExists'],
    [sdk.constants.errSecAuthFailed, 'PermissionDenied'],
    [sdk.constants.errSecInteractionNotAllowed, 'PermissionDenied'],
    [sdk.constants.errSecMissingEntitlement, 'PermissionDenied'],
    [sdk.constants.errSecCSUnsigned, 'InvalidData'],
    [sdk.constants.errSecCSSignatureFailed, 'InvalidData'],
    [sdk.constants.errSecCSReqFailed, 'InvalidData'],
]);

// --- [SERVICES] ------------------------------------------------------------------------

class Ffi extends Context.Service<Ffi>()('@rasm/darwin/ffi', {
    make: Effect.gen(function* () {
        const ffi = yield* Effect.tryPromise({ try: () => import('node:ffi'), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'NotFound', module: Ffi.key, method: 'make', pathOrDescriptor: 'node:ffi', cause }) });
        const { functions: native, lib } = yield* Effect.acquireDisposable(Effect.try({ try: () => ffi.dlopen(null, sdk.functions), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', module: Ffi.key, method: 'make', syscall: 'dlopen', cause }) }));
        const { objc_msgSend: messenger, ...symbols } = yield* Effect.all(
            Record.map(sdk.symbols, (name) => Effect.try({ try: () => lib.getSymbol(name), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'NotFound', module: Ffi.key, method: 'make', syscall: 'dlsym', pathOrDescriptor: name, cause }) })),
        );
        const classNames = Array.dedupe(Array.filterMap(Record.values(sdk.methods), (method) => ('receiver' in method ? Result.succeed(method.receiver) : Result.failVoid)));
        const classes = new Map(
            yield* Effect.forEach(classNames, (name): Effect.Effect<readonly [string, bigint], PlatformError.PlatformError> => {
                const handle = native.objc_getClass(name);
                return handle === 0n ? PlatformError.systemError({ _tag: 'NotFound', module: Ffi.key, method: 'make', syscall: 'objc_getClass', pathOrDescriptor: name }) : Effect.succeed([name, handle] as const);
            }),
        );
        const send = yield* Effect.try({
            try: () => bindMethods(lib, messenger, native.sel_registerName, classes),
            catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', module: Ffi.key, method: 'make', syscall: 'toFunction', cause }),
        });
        const location = native.__error();
        const readErrno = () => ffi.getInt32(location);
        const clearErrno = () => {
            ffi.setInt32(location, 0, 0);
        };
        const failPosix = (call: Call, code = readErrno()) => {
            const name = ERRNO_NAMES.get(code);
            const buffer = Buffer.alloc(256);
            const end = native.strerror_r(code, buffer, buffer.byteLength) === 0 ? buffer.indexOf(0) : -2;
            const message = end === -2 ? 'unknown error' : buffer.toString('utf-8', 0, end === -1 ? buffer.byteLength : end);
            return PlatformError.systemError({ _tag: classifyErrno(name), ...call, description: `${message} (${name ?? code})` });
        };
        const failMach = (call: Call, code: number) =>
            PlatformError.systemError({
                _tag: MACH_TAGS.get(code) ?? 'Unknown',
                ...call,
                description: `${ffi.toString(native.mach_error_string(code)) ?? 'unknown Mach error'} (${KERN_RETURN_NAMES.get(code) ?? code})`,
            });
        const readCFString = (ref: bigint) => {
            if (ref === 0n) {
                return '';
            }
            const external = native.CFStringCreateExternalRepresentation(null, ref, sdk.constants.kCFStringEncodingUTF16LE, 0);
            if (external === 0n) {
                return '';
            }
            using stack = new DisposableStack();
            const data = stack.adopt(external, native.CFRelease);
            const length = Number(native.CFDataGetLength(data));
            const bytes = length > 0 ? native.CFDataGetBytePtr(data) : 0n;
            return bytes === 0n ? '' : ffi.toBuffer(bytes, length, false).toString('utf16le');
        };
        const readOwnedCFString = (ref: bigint): Option.Option<string> => {
            if (ref === 0n) {
                return Option.none();
            }
            using stack = new DisposableStack();
            return Option.some(readCFString(stack.adopt(ref, native.CFRelease)));
        };
        const describeCFError = (error: bigint): Option.Option<string> => (error === 0n ? Option.none() : readOwnedCFString(native.CFErrorCopyDescription(error)));
        const failSecurity = (call: Call, status: number, error = 0n) =>
            PlatformError.systemError({
                _tag: SECURITY_TAGS.get(status) ?? 'Unknown',
                ...call,
                ...Record.getSomes({ description: Option.orElse(describeCFError(error), () => readOwnedCFString(native.SecCopyErrorMessageString(status, null))) }),
            });
        return { ffi, native, symbols, send, readErrno, clearErrno, failPosix, failMach, failSecurity, readCFString, describeCFError };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
    static readonly scopedStack = Effect.acquireDisposable(Effect.sync(() => new DisposableStack()));
    static readonly minBytes = (fields: Record.ReadonlyRecord<string, Field>): number => Array.reduce(Record.values(fields), 0, (end, field) => Math.max(end, field.offset + (field.type === 'cstring' ? field.size : SCALAR_SIZES[field.type])));
    static readonly readInt32 = (buffer: Uint8Array, offset = 0): number => new DataView(buffer.buffer, buffer.byteOffset, buffer.byteLength).getInt32(offset, LITTLE_ENDIAN);
    static readonly decodeStruct =
        <Fields extends Record.ReadonlyRecord<string, Field>>(fields: Fields) =>
        (record: Uint8Array | DataView) => {
            const view = isDataView(record) ? record : new DataView(record.buffer, record.byteOffset, record.byteLength);
            return Struct.map(
                fields,
                Struct.lambda<Read>((field) => {
                    if (field.type === 'cstring') {
                        if (field.offset < 0 || field.offset + field.size > view.byteLength) {
                            throw new RangeError('Offset is outside the bounds of the DataView');
                        }
                        const bytes = Buffer.from(view.buffer, view.byteOffset + field.offset, field.size);
                        const end = bytes.indexOf(0);
                        return bytes.toString('utf-8', 0, end === -1 ? field.size : end);
                    }
                    return READERS[field.type](view, field.offset);
                }),
            );
        };
    static readonly decodeEnum = <const Name extends string, Value extends number | string>(group: Record.ReadonlyRecord<Name, Value>, value: [NoInfer<Value>] extends [number] ? number : [NoInfer<Value>] extends [string] ? string : never, call: Call): Effect.Effect<Name, PlatformError.PlatformError> =>
        Record.findFirst(group, (member) => Object.is(member, value)).pipe(
            Option.map(([name]) => name),
            Effect.fromOption(() => PlatformError.systemError({ _tag: 'InvalidData', ...call, description: `${value} matches none of ${DISJUNCTION.format(Record.keys(group))}` })),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const bindMethods = (lib: DynamicLibrary, messenger: bigint, registerSelector: (name: string) => bigint, classes: ReadonlyMap<string, bigint>) =>
    Struct.map(
        sdk.methods,
        Struct.lambda<Send>((method) => {
            const message = lib.toFunction<FunctionSignature>(messenger, method.signature);
            const named = registerSelector(method.selector);
            const className = 'receiver' in method ? method.receiver : undefined;
            if (className === undefined) {
                return (receiver: unknown, ...rest: readonly unknown[]): unknown => message(receiver, named, ...rest);
            }
            const bound = classes.get(className);
            return (...rest: readonly unknown[]): unknown => message(bound, named, ...rest);
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ffi };
