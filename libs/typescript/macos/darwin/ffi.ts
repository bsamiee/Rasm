import { Buffer } from 'node:buffer';
import type { DynamicLibrary, FunctionSignature, WrappedFunctionFromSignature } from 'node:ffi';
import { findPackageJSON } from 'node:module';
import { constants, endianness } from 'node:os';
import { dirname, isAbsolute, join, relative } from 'node:path';
import { execPath } from 'node:process';
import { isSea } from 'node:sea';
import { getSystemErrorMap } from 'node:util';
import { Format } from '@rasm/format/format';
import { systemError } from '@rasm/process/posix/errno';
import { Context, Effect, Function, Layer, Match, Option, PlatformError, Record, Struct, UndefinedOr } from 'effect';
import { sdk } from '#/sdk';

// --- [VALUES] --------------------------------------------------------------------------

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
} satisfies Partial<Record.ReadonlyRecord<keyof (typeof sdk.enumerations.kern_return_t & typeof sdk.enumerations.OSStatus & typeof sdk.enumerations.notify_status), PlatformError.SystemErrorTag>>;

// --- [TYPES] ---------------------------------------------------------------------------

type Call = Parameters<typeof systemError>[0];
type Field = { readonly offset: number; readonly type: keyof typeof READERS } | { readonly offset: number; readonly type: 'cstring'; readonly size: number };
interface Read extends Struct.Lambda {
    (field: Field): number | bigint | string;
    readonly '~lambda.out': Extract<this['~lambda.in'], Field>['type'] extends 'cstring' ? string : ReturnType<(typeof READERS)[Exclude<Extract<this['~lambda.in'], Field>['type'], 'cstring'>]>;
}
type Definition = (typeof sdk.functions)[keyof typeof sdk.functions];
interface Bind extends Struct.Lambda {
    (definition: Definition): (...args: readonly unknown[]) => unknown;
    readonly '~lambda.out': WrappedFunctionFromSignature<Extract<this['~lambda.in'], Definition>>;
}

class Ffi extends Context.Service<Ffi>()('@rasm/darwin/ffi', {
    make: Effect.gen(function* () {
        const ffi = yield* Effect.tryPromise({ try: () => import('node:ffi'), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'NotFound', module: Ffi.key, method: 'make', pathOrDescriptor: 'node:ffi', cause }) });
        const images = yield* Effect.acquireDisposable(Effect.sync(() => new DisposableStack()));
        const directory = isSea() ? join(dirname(execPath), '..', 'Frameworks') : UndefinedOr.map(findPackageJSON(import.meta.url), (manifest) => join(dirname(manifest), 'sdk'));
        const opened = new Map<string, DynamicLibrary>();
        const library = (image: string) => opened.getOrInsertComputed(image, (installed) => images.use(new ffi.DynamicLibrary(isAbsolute(installed) || directory === undefined ? installed : join(directory, relative('@rpath', installed)))));
        const resolve = Function.memoize((definition: Definition) => library(definition.image).getFunction<FunctionSignature>(definition.symbol, definition));
        const functions = Struct.map(
            sdk.functions,
            Struct.lambda<Bind>((definition) => Object.defineProperties((...args: readonly unknown[]): unknown => resolve(definition)(...args), { name: { value: definition.symbol }, pointer: { get: () => resolve(definition).pointer } })),
        );
        const symbols = Record.map(sdk.symbols, (image, name) => () => library(image).getSymbol(name));
        const failPosix = (call: Call, code: number) => systemError({ ...call, code: ERRNO_NAMES.get(code), description: `${ffi.toString(functions.strerror(code))} (${ERRNO_NAMES.get(code) ?? code})` });
        return {
            ffi,
            functions,
            symbols,
            failPosix,
            checkErrno: <A extends number | bigint>(call: Call, run: () => A, failed = (result: A, errno: number) => result < 0 || (result === 0 && errno !== 0)) =>
                Effect.suspend(() => {
                    ffi.setInt32(functions.__error(), 0, 0);
                    const result = run();
                    const errno = ffi.getInt32(functions.__error());
                    return failed(result, errno) ? Effect.fail(failPosix(call, errno)) : Effect.succeed(result);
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
                    Match.value(field).pipe(
                        Match.when({ type: 'cstring' }, ({ offset, size }) => {
                            const start = Option.getOrThrowWith(
                                Option.liftPredicate(offset, (at) => at >= 0 && at + size <= view.byteLength),
                                () => new RangeError(`C string at ${offset} of size ${size} exceeds ${view.byteLength} bytes`),
                            );
                            const bytes = Buffer.from(view.buffer, view.byteOffset + start, size);
                            const end = bytes.indexOf(0);
                            return bytes.toString('utf-8', 0, end === -1 ? undefined : end);
                        }),
                        Match.orElse(({ type, offset }) => READERS[type](view, offset)),
                    ),
                ),
            );
        };
    static readonly decodeEnum = <const Name extends string, Value extends number | string>(group: Record.ReadonlyRecord<Name, Value>, value: [NoInfer<Value>] extends [number] ? number : [NoInfer<Value>] extends [string] ? string : never, call: Call): Effect.Effect<Name, PlatformError.PlatformError> =>
        Record.findFirst(group, (member) => Object.is(member, value)).pipe(
            Option.map(([name]) => name),
            Effect.fromOption(() => PlatformError.systemError({ _tag: 'InvalidData', ...call, description: `${value} matches none of ${new Format({ locales: 'en' }).list(Record.keys(group), { type: 'disjunction' })}` })),
        );
    static readonly failStatus = <const Name extends string>(group: Record.ReadonlyRecord<Name, number>, code: number, { description, ...call }: Call) => {
        const name = Option.map(
            Record.findFirst(group, (member) => member === code),
            ([held]) => held,
        );
        const label = Option.getOrElse(name, () => code);
        return PlatformError.systemError({ ...call, _tag: Option.flatMap(name, (held) => Record.get(TAGS, held)).pipe(Option.getOrElse(() => 'Unknown' as const)), description: UndefinedOr.match(description, { onUndefined: () => `${label}`, onDefined: (text) => `${text} (${label})` }) });
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ffi };
