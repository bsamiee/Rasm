import { Buffer } from 'node:buffer';
import type { FunctionSignature, WrappedFunctionFromSignature } from 'node:ffi';
import { constants, endianness } from 'node:os';
import { getSystemErrorMap } from 'node:util';
import { Format } from '@rasm/format/format';
import { systemError } from '@rasm/process/errno';
import { Array, Context, Effect, Layer, Option, PlatformError, Record, Result, Struct } from 'effect';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type Call = Parameters<typeof systemError>[0];
type Field = { readonly offset: number; readonly type: keyof typeof READERS } | { readonly offset: number; readonly type: 'cstring'; readonly size: number };
interface Read extends Struct.Lambda {
    (field: Field): number | bigint | string;
    readonly '~lambda.out': Extract<this['~lambda.in'], Field>['type'] extends 'cstring' ? string : ReturnType<(typeof READERS)[Exclude<Extract<this['~lambda.in'], Field>['type'], 'cstring'>]>;
}
type Method = (typeof sdk.methods)[keyof typeof sdk.methods];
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
const ERRNO_NAMES: ReadonlyMap<number, string> = new Map([
    ...getSystemErrorMap()
        .entries()
        .filter(([code]) => code < 0)
        .map(([code, [name]]) => [-code, name] as const),
    ...Record.toEntries(constants.errno).map(([name, code]) => [code, name] as const),
]);
const TAGS: Record.ReadonlyRecord<string, PlatformError.SystemErrorTag> = {
    KERN_NO_ACCESS: 'PermissionDenied',
    KERN_DENIED: 'PermissionDenied',
    KERN_PROTECTION_FAILURE: 'PermissionDenied',
    KERN_NOT_FOUND: 'NotFound',
    KERN_OPERATION_TIMED_OUT: 'TimedOut',
    errSecItemNotFound: 'NotFound',
    errSecCSStaticCodeNotFound: 'NotFound',
    errSecCSNoSuchCode: 'NotFound',
    errSecDuplicateItem: 'AlreadyExists',
    errSecAuthFailed: 'PermissionDenied',
    errSecInteractionNotAllowed: 'PermissionDenied',
    errSecMissingEntitlement: 'PermissionDenied',
    errSecCSUnsigned: 'InvalidData',
    errSecCSSignatureFailed: 'InvalidData',
    errSecCSReqFailed: 'InvalidData',
    NOTIFY_STATUS_NOT_AUTHORIZED: 'PermissionDenied',
} satisfies Partial<Record.ReadonlyRecord<keyof typeof sdk.enumerations.kern_return_t | keyof typeof sdk.enumerations.OSStatus | keyof typeof sdk.enumerations.notify_status, PlatformError.SystemErrorTag>>;

// --- [SERVICES] ------------------------------------------------------------------------

class Ffi extends Context.Service<Ffi>()('@rasm/darwin/ffi', {
    make: Effect.gen(function* () {
        const ffi = yield* Effect.tryPromise({ try: () => import('node:ffi'), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'NotFound', module: Ffi.key, method: 'make', pathOrDescriptor: 'node:ffi', cause }) });
        const receivers = Array.filterMap(Record.values(sdk.methods), (method) => ('receiver' in method ? Result.succeed(method) : Result.failVoid));
        yield* Effect.forEach(
            new Set([...Record.values(sdk.functions).map(Struct.get('image')), ...Record.values(sdk.symbols), ...receivers.map(Struct.get('image'))]),
            (image) => Effect.acquireDisposable(Effect.try({ try: () => new ffi.DynamicLibrary(image), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'NotFound', module: Ffi.key, method: 'make', syscall: 'dlopen', pathOrDescriptor: image, cause }) })),
            { discard: true },
        );
        const { functions, lib } = yield* Effect.acquireDisposable(Effect.try({ try: () => ffi.dlopen(null, sdk.functions), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', module: Ffi.key, method: 'make', syscall: 'dlopen', cause }) }));
        const symbols = yield* Effect.all(Record.map(sdk.symbols, (_, name) => Effect.try({ try: () => lib.getSymbol(name), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'NotFound', module: Ffi.key, method: 'make', syscall: 'dlsym', pathOrDescriptor: name, cause }) })));
        const classes = yield* Effect.all(
            Record.fromIterableWith(
                receivers.map(Struct.get('receiver')),
                (name) =>
                    [
                        name,
                        Effect.sync(() => functions.objc_getClass(name)).pipe(
                            Effect.filterOrFail(
                                (handle) => handle !== 0n,
                                (): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'NotFound', module: Ffi.key, method: 'make', syscall: 'objc_getClass', pathOrDescriptor: name }),
                            ),
                        ),
                    ] as const,
            ),
        );
        const failPosix = (call: Call, code: number) => systemError({ ...call, code: ERRNO_NAMES.get(code), description: `${ffi.toString(functions.strerror(code))} (${ERRNO_NAMES.get(code) ?? code})` });
        return {
            ffi,
            functions,
            symbols,
            send: yield* Effect.try({
                try: () =>
                    Struct.map(
                        sdk.methods,
                        Struct.lambda<Send>((method) => {
                            const message = lib.toFunction<FunctionSignature>(symbols.objc_msgSend, method.signature);
                            const selector = functions.sel_registerName(method.selector);
                            return 'receiver' in method ? (...rest: readonly unknown[]): unknown => message(classes[method.receiver], selector, ...rest) : (receiver: unknown, ...rest: readonly unknown[]): unknown => message(receiver, selector, ...rest);
                        }),
                    ),
                catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', module: Ffi.key, method: 'make', syscall: 'toFunction', cause }),
            }),
            failPosix,
            checkErrno: <A extends number | bigint>(call: Call, run: () => A, failed = (result: A, errno: number) => result < 0 || (result === 0 && errno !== 0)) =>
                Effect.suspend(() => {
                    ffi.setInt32(functions.__error(), 0, 0);
                    const result = run();
                    const errno = ffi.getInt32(functions.__error());
                    return Effect.succeed(result).pipe(
                        Effect.filterOrFail(
                            (held) => !failed(held, errno),
                            () => failPosix(call, errno),
                        ),
                    );
                }),
            checkMach: (call: Call, run: () => number) =>
                Effect.sync(run).pipe(
                    Effect.filterOrFail(
                        (code) => code === 0,
                        (code): PlatformError.PlatformError => Ffi.failStatus(sdk.enumerations.kern_return_t, code, { ...call, description: ffi.toString(functions.mach_error_string(code)) ?? undefined }),
                    ),
                ),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
    static readonly scopedStack = Effect.acquireDisposable(Effect.sync(() => new DisposableStack()));
    static readonly decodeStruct =
        <Fields extends Record.ReadonlyRecord<string, Field>>(fields: Fields) =>
        (record: Uint8Array) => {
            const view = new DataView(record.buffer, record.byteOffset, record.byteLength);
            return Struct.map(
                fields,
                Struct.lambda<Read>((field) =>
                    field.type === 'cstring'
                        ? Buffer.from(record.buffer, record.byteOffset + field.offset, field.size)
                              .toString('utf-8')
                              .replace(/\0.*$/su, '')
                        : READERS[field.type](view, field.offset),
                ),
            );
        };
    static readonly decodeEnum = <const Name extends string, Value extends number | string>(group: Record.ReadonlyRecord<Name, Value>, value: [NoInfer<Value>] extends [number] ? number : [NoInfer<Value>] extends [string] ? string : never, call: Call): Effect.Effect<Name, PlatformError.PlatformError> =>
        Record.findFirst(group, (member) => Object.is(member, value)).pipe(
            Option.map(([name]) => name),
            Effect.fromOption(() => PlatformError.systemError({ _tag: 'InvalidData', ...call, description: `${value} matches none of ${new Format({}).list(Record.keys(group), 'disjunction')}` })),
        );
    static readonly failStatus = <const Name extends string>(group: Record.ReadonlyRecord<Name, number>, code: number, { description, ...call }: Call) => {
        const name = Option.map(
            Record.findFirst(group, (member) => member === code),
            ([held]) => held,
        );
        const label = Option.getOrElse(name, () => code);
        return PlatformError.systemError({
            ...call,
            _tag: Option.flatMap(name, (held) => Record.get(TAGS, held)).pipe(Option.getOrElse(() => 'Unknown' as const)),
            description: Option.match(Option.fromUndefinedOr(description), { onNone: () => `${label}`, onSome: (text) => `${text} (${label})` }),
        });
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ffi };
