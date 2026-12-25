import { Buffer } from 'node:buffer';
import { X509Certificate } from 'node:crypto';
import type { DynamicLibrary, FunctionSignature, WrappedFunctionFromSignature } from 'node:ffi';
import { findPackageJSON } from 'node:module';
import { constants, endianness } from 'node:os';
import { dirname, isAbsolute, join, relative } from 'node:path';
import { execPath } from 'node:process';
import { isSea } from 'node:sea';
import { getSystemErrorMap } from 'node:util';
import { Format } from '@rasm/intl/format';
import { systemError } from '@rasm/process/system-error';
import { Array, Context, DateTime, Effect, Function, Layer, Match, Option, PlatformError, Predicate, Record, Result, type Scope, Struct, UndefinedOr } from 'effect';
import type { PropertyList } from '#/property-list';
import { sdk } from '#/sdk';

// --- [VALUES] --------------------------------------------------------------------------

const LITTLE_ENDIAN = endianness() === 'LE';
const READERS = {
    i8: (view, { offset }) => view.getInt8(offset),
    u8: (view, { offset }) => view.getUint8(offset),
    i16: (view, { offset }) => view.getInt16(offset, LITTLE_ENDIAN),
    u16: (view, { offset }) => view.getUint16(offset, LITTLE_ENDIAN),
    i32: (view, { offset }) => view.getInt32(offset, LITTLE_ENDIAN),
    u32: (view, { offset }) => view.getUint32(offset, LITTLE_ENDIAN),
    i64: (view, { offset }) => view.getBigInt64(offset, LITTLE_ENDIAN),
    u64: (view, { offset }) => view.getBigUint64(offset, LITTLE_ENDIAN),
    f32: (view, { offset }) => view.getFloat32(offset, LITTLE_ENDIAN),
    f64: (view, { offset }) => view.getFloat64(offset, LITTLE_ENDIAN),
    cstring: (view, { offset, size = 1 }) => {
        view.getUint8(offset + size - 1);
        const field = Buffer.from(view.buffer, view.byteOffset + offset, size);
        const end = field.indexOf(0);
        return field.toString('utf-8', 0, end === -1 ? size : end);
    },
} satisfies Record.ReadonlyRecord<string, (view: DataView, field: { readonly offset: number; readonly size?: number }) => number | bigint | string>;
const ERRNO: Record.ReadonlyRecord<string, number> = {
    ...Record.fromEntries(
        getSystemErrorMap()
            .entries()
            .map(([code, [name]]) => [name, -code] as const),
    ),
    ...constants.errno,
};
const ERROR_TAGS: Record.ReadonlyRecord<string, PlatformError.SystemErrorTag> = {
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
type Field = { readonly offset: number; readonly type: Exclude<keyof typeof READERS, 'cstring'> } | { readonly offset: number; readonly type: 'cstring'; readonly size: number };
interface Read extends Struct.Lambda {
    (field: Field): number | bigint | string;
    readonly '~lambda.out': ReturnType<(typeof READERS)[Extract<this['~lambda.in'], Field>['type']]>;
}
type Definition = FunctionSignature & { readonly symbol: string; readonly image: string };
interface Bind extends Struct.Lambda {
    (definition: Definition): (...args: readonly unknown[]) => unknown;
    readonly '~lambda.out': WrappedFunctionFromSignature<Extract<this['~lambda.in'], Definition>>;
}
type Reader<Leaf> = readonly [identify: () => bigint, read: (ref: bigint) => Option.Option<PropertyList<Leaf>>];
type Decoded = PropertyList<URL | X509Certificate>;

class Ffi extends Context.Service<Ffi>()('@rasm/darwin/ffi', {
    make: Effect.gen(function* () {
        const module: string = Ffi.key;
        const ffi = yield* Effect.tryPromise({ try: () => import('node:ffi'), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'NotFound', module, method: 'make', pathOrDescriptor: 'node:ffi', cause }) });
        const libraryStack = yield* Effect.acquireDisposable(Effect.sync(() => new DisposableStack()));
        const directory = isSea() ? join(dirname(execPath), '..', 'Frameworks') : UndefinedOr.map(findPackageJSON(import.meta.url), (manifest) => join(dirname(manifest), 'native'));
        const libraries = new Map<string, DynamicLibrary>();
        const library = (image: string) => libraries.getOrInsertComputed(image, (installed) => libraryStack.use(new ffi.DynamicLibrary(isAbsolute(installed) || directory === undefined ? installed : join(directory, relative('@rpath', installed)))));
        const resolve = Function.memoize((definition: Definition) => library(definition.image).getFunction<FunctionSignature>(definition.symbol, definition));
        const bind = <const Definitions extends Record.ReadonlyRecord<string, Definition>>(definitions: Definitions) =>
            Struct.map(
                definitions,
                Struct.lambda<Bind>((definition) => Object.defineProperties((...args: readonly unknown[]): unknown => resolve(definition)(...args), { name: { value: definition.symbol }, pointer: { get: () => resolve(definition).pointer } })),
            );
        const functions = bind(sdk.functions);
        const symbols = Record.map(sdk.symbols, (image, name) => () => library(image).getSymbol(name));
        const { kCFStringEncodingUTF16LE, kCFNumberFloat64Type, kCFNumberSInt64Type, kCFAbsoluteTimeIntervalSince1970 } = sdk.constants;
        const { darwin_cf_integer_representation_signed, darwin_cf_integer_representation_unsigned } = sdk.enumerations.darwin_cf_integer_representation;

        // --- [READING]

        const adopt = (stack: DisposableStack, ref: bigint) => Option.map(Option.liftPredicate(ref, Predicate.isTruthy), (owned) => stack.adopt(owned, functions.CFRelease));
        const readCopied = <A>(copied: bigint, read: (owned: bigint) => Option.Option<A>): Option.Option<A> => {
            using stack = new DisposableStack();
            return Option.flatMap(adopt(stack, copied), read);
        };
        const readData = (data: bigint) => {
            const length = Number(functions.CFDataGetLength(data));
            return length === 0 ? Buffer.alloc(0) : ffi.toBuffer(functions.CFDataGetBytePtr(data), length);
        };
        const readString = (text: bigint) => readCopied(functions.CFStringCreateExternalRepresentation(null, text, kCFStringEncodingUTF16LE, 0), (data) => Option.some(readData(data).toString('utf16le')));
        const readNumber = (number: bigint) => {
            const integer = new BigUint64Array(1);
            const float = new Float64Array(1);
            return Match.value(functions.darwin_cf_number_read_integer(number, integer)).pipe(
                Match.when(darwin_cf_integer_representation_signed, () => Option.fromUndefinedOr(new BigInt64Array(integer.buffer)[0])),
                Match.when(darwin_cf_integer_representation_unsigned, () => Option.fromUndefinedOr(integer[0])),
                Match.orElse(() => (functions.CFNumberGetValue(number, kCFNumberFloat64Type, float) === 0 ? Option.none() : Option.fromUndefinedOr(float[0]))),
                Option.map((value) => {
                    const converted = Number(value);
                    return Number.isSafeInteger(converted) ? converted : value;
                }),
            );
        };
        const readElements = <A>(array: bigint, read: (element: bigint) => A) =>
            Array.allocate(Number(functions.CFArrayGetCount(array)))
                .keys()
                .map((index) => read(functions.CFArrayGetValueAtIndex(array, index)))
                .toArray();
        const reader = <Leaf>(leaves: readonly Reader<Leaf>[]) => {
            const readers: readonly Reader<Leaf>[] = [
                [functions.CFStringGetTypeID, readString],
                [functions.CFNumberGetTypeID, readNumber],
                [functions.CFBooleanGetTypeID, (boolean) => Option.some(functions.CFBooleanGetValue(boolean) !== 0)],
                [functions.CFDateGetTypeID, (date) => DateTime.make(Math.round((functions.CFDateGetAbsoluteTime(date) + kCFAbsoluteTimeIntervalSince1970) * 1000))],
                [functions.CFDataGetTypeID, (data) => Option.some(readData(data))],
                [functions.CFArrayGetTypeID, (array) => Option.some(Array.getSomes(readElements(array, read)))],
                [
                    functions.CFDictionaryGetTypeID,
                    (dictionary) => {
                        const count = Number(functions.CFDictionaryGetCount(dictionary));
                        const keys = new BigUint64Array(count);
                        const values = new BigUint64Array(count);
                        functions.CFDictionaryGetKeysAndValues(dictionary, keys, values);
                        return Option.some(Record.fromEntries(Array.getSomes(Array.zipWith(keys, values, (key, value) => Option.all([Option.map(Option.filter(read(key), Predicate.or(Predicate.isString, Predicate.or(Predicate.isNumber, Predicate.isBigInt))), String), read(value)])))));
                    },
                ],
                ...leaves,
            ];
            const byType = new Map<bigint, Option.Option<Reader<Leaf>>>();
            const read = (ref: bigint): Option.Option<PropertyList<Leaf>> =>
                ref === 0n
                    ? Option.none()
                    : Option.flatMap(
                          byType.getOrInsertComputed(functions.CFGetTypeID(ref), (type) => Array.findFirst(readers, ([identify]) => identify() === type)),
                          ([, held]) => held(ref),
                      );
            return read;
        };
        const readPropertyList = reader<never>([]);
        const readValue: (ref: bigint) => Option.Option<Decoded> = reader<URL | X509Certificate>([
            [functions.CFURLGetTypeID, (url) => readCopied(functions.CFURLCopyAbsoluteURL(url), (absolute) => Option.flatMapNullishOr(readString(functions.CFURLGetString(absolute)), (href) => URL.parse(href)))],
            [functions.SecCertificateGetTypeID, (certificate) => readCopied(functions.SecCertificateCopyData(certificate), (data) => Option.liftThrowable(() => new X509Certificate(readData(data)))())],
            [
                functions.SecRequirementGetTypeID,
                (requirement) => {
                    const text = new BigUint64Array(1);
                    return functions.SecRequirementCopyString(requirement, 0, text) === sdk.enumerations.OSStatus.errSecSuccess ? readCopied(text[0] ?? 0n, readString) : Option.none();
                },
            ],
            [functions.SecTrustGetTypeID, (trust) => readCopied(functions.SecTrustCopyCertificateChain(trust), readValue)],
        ]);
        const describeError = (error: bigint) => readCopied(error, (held) => readCopied(functions.CFErrorCopyDescription(held), readString));
        const namesOf = Function.memoize((keys: Record.ReadonlyRecord<string, string>): ReadonlyMap<string, string> => new Map(Record.collect(keys, (name, raw) => [raw, name] as const)));

        // --- [WRITING]

        const create = <Args extends readonly unknown[]>(stack: DisposableStack, call: Call, syscall: { (...args: Args): bigint; readonly name: string }, ...args: Args): Result.Result<bigint, PlatformError.PlatformError> =>
            Result.fromOption(adopt(stack, syscall(...args)), () => PlatformError.systemError({ _tag: 'Unknown', ...call, syscall: syscall.name, description: 'returned a null reference' }));
        const creating = { module, method: 'createValue' };
        const createValue: (value: PropertyList, stack: DisposableStack) => Result.Result<bigint, PlatformError.PlatformError> = Match.fn((value: PropertyList, _: DisposableStack) => (Predicate.isNumber(value) && Number.isSafeInteger(value) ? BigInt(value) : value)).pipe(
            Match.when(Match.string, (text, _, stack) => create(stack, creating, functions.CFStringCreateWithBytes, null, Buffer.from(text, 'utf16le'), text.length * 2, kCFStringEncodingUTF16LE, 0)),
            Match.when(Match.boolean, (flag, _, stack) => create(stack, creating, functions.CFRetain, ffi.getUint64(flag ? symbols.kCFBooleanTrue() : symbols.kCFBooleanFalse()))),
            Match.when(
                (held: unknown): held is bigint => Predicate.isBigInt(held) && BigInt.asIntN(64, held) === held,
                (held, _, stack) => create(stack, creating, functions.CFNumberCreate, null, kCFNumberSInt64Type, BigInt64Array.of(held)),
            ),
            Match.when(
                (held: unknown): held is bigint => Predicate.isBigInt(held) && BigInt.asUintN(64, held) === held,
                (held, _, stack) => create(stack, creating, functions.darwin_cf_number_create_uint64, held),
            ),
            Match.when(Match.bigint, (held) => Result.fail(PlatformError.badArgument({ ...creating, description: `${held} lies outside ${BigInt.asIntN(64, 1n << 63n)} to ${BigInt.asUintN(64, -1n)}` }))),
            Match.when(Match.number, (held, _, stack) => create(stack, creating, functions.CFNumberCreate, null, kCFNumberFloat64Type, Float64Array.of(held))),
            Match.when(Predicate.isUint8Array, (bytes, _, stack) => create(stack, creating, functions.CFDataCreate, null, bytes, bytes.byteLength)),
            Match.when(DateTime.isDateTime, (date, _, stack) => create(stack, creating, functions.CFDateCreate, null, (DateTime.toEpochMillis(date) - kCFAbsoluteTimeIntervalSince1970 * 1000) / 1000)),
            Match.when(Array.isArray<PropertyList>, (items, _, stack) => Result.flatMap(createValues(items, stack), (refs) => create(stack, creating, functions.CFArrayCreate, null, refs, refs.length, symbols.kCFTypeArrayCallBacks()))),
            Match.orElse((record, _, stack) =>
                Result.flatMap(Result.all([createValues(Record.keys(record), stack), createValues(Record.values(record), stack)]), ([keys, values]) =>
                    create(stack, creating, functions.CFDictionaryCreate, null, keys, values, keys.length, symbols.kCFTypeDictionaryKeyCallBacks(), symbols.kCFTypeDictionaryValueCallBacks()),
                ),
            ),
        );
        const createValues = (values: readonly PropertyList[], stack: DisposableStack) => Result.map(Result.all(values.map((value) => createValue(value, stack))), (refs) => BigUint64Array.from(refs));

        // --- [CHECKING]

        const attempt = <A>({ module: owner, method }: Call, run: () => A): Effect.Effect<A, PlatformError.PlatformError> =>
            Effect.sync(run).pipe(Effect.catchDefect((cause) => (Predicate.hasProperty(cause, 'code') && cause.code === 'ERR_INVALID_ARG_VALUE' ? Effect.fail(PlatformError.badArgument({ module: owner, method, cause })) : Effect.die(cause))));
        const describePosix = (code: number) => ffi.toString(functions.strerror(code)) ?? undefined;
        const checkCode = (group: Record.ReadonlyRecord<string, number>, describe: (code: number) => string | undefined) => (call: Call, run: () => number) =>
            attempt(call, run).pipe(
                Effect.filterOrFail(
                    (code) => code === 0,
                    (code) => Ffi.statusError(group, code, { ...call, description: describe(code) }),
                ),
            );
        const checkErrno = <A extends number | bigint>(call: Call, run: () => A, failed: (result: A, errno: number) => boolean = (result) => result < 0) =>
            attempt(call, () => {
                const slot = functions.__error();
                ffi.setInt32(slot, 0, 0);
                return { result: run(), errno: ffi.getInt32(slot) };
            }).pipe(
                Effect.filterOrFail(
                    ({ result, errno }) => !failed(result, errno),
                    ({ errno }) => Ffi.statusError(ERRNO, errno, { ...call, description: describePosix(errno) }),
                ),
                Effect.map(({ result }) => result),
            );
        return {
            ffi,
            bind,
            functions,
            symbols,
            adopt,
            create,
            createValue,
            describeError,
            readCopied,
            readData,
            readElements,
            readPropertyList,
            readString,
            readValue,
            readDictionary: <const Names extends Record.ReadonlyRecord<string, string>>(ref: bigint, keys: Names, call: Call): Effect.Effect<{ readonly [Name in keyof Names]?: Decoded } & Record.ReadonlyRecord<string, Decoded>, PlatformError.PlatformError> =>
                readValue(ref).pipe(
                    Option.filter(Ffi.isDictionary),
                    Option.map(Record.mapKeys((raw) => namesOf(keys).get(raw) ?? raw)),
                    Effect.fromOption(() => Ffi.invalidError(call, 'returned no CFDictionary')),
                ),
            attempt,
            checkErrno,
            sysctl: (call: Call, mib: Int32Array) => (area: Buffer | null) =>
                Effect.suspend(() => {
                    const length = BigUint64Array.of(BigInt(area?.length ?? 0));
                    return checkErrno(
                        { ...call, syscall: functions.sysctl.name },
                        () => functions.sysctl(mib, mib.length, area, length, null, 0n),
                        (result, errno) => result < 0 && errno !== constants.errno.ENOMEM,
                    ).pipe(Effect.map(() => Number(length[0])));
                }),
            checkMach: checkCode(sdk.enumerations.kern_return_t, (code) => ffi.toString(functions.mach_error_string(code)) ?? undefined),
            checkNotify: checkCode(sdk.enumerations.notify_status, Function.constUndefined),
            checkPosix: checkCode(ERRNO, describePosix),
            checkStatus: Effect.fnUntraced(function* (call: Call, run: (out: { readonly result: BigUint64Array; readonly error: BigUint64Array }) => number): Effect.fn.Return<bigint, PlatformError.PlatformError, Scope.Scope> {
                const stack = yield* Ffi.scopedStack;
                const out = { result: new BigUint64Array(1), error: new BigUint64Array(1) };
                const status = run(out);
                const [result = 0n] = out.result;
                adopt(stack, result);
                return yield* status === sdk.enumerations.OSStatus.errSecSuccess
                    ? Effect.succeed(result)
                    : Effect.fail(Ffi.statusError(sdk.enumerations.OSStatus, status, { ...call, ...Record.getSomes({ description: Option.orElse(describeError(out.error[0] ?? 0n), () => readCopied(functions.SecCopyErrorMessageString(status, null), readString)) }) }));
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
    static readonly scopedStack = Effect.acquireDisposable(Effect.sync(() => new DisposableStack()));

    // --- [ERRORS]

    static readonly describeCall =
        (module: string) =>
        (method: string, syscall?: { readonly name: string }, pathOrDescriptor?: string | number): Call => ({ module, method, syscall: syscall?.name, pathOrDescriptor });
    static readonly invalidError = (call: Call, cause: string | Error): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'InvalidData', ...call, ...(Predicate.isString(cause) ? { description: cause } : { description: cause.message, cause }) });
    static readonly notFoundError = (call: Call, description: string): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'NotFound', ...call, description });
    static readonly statusError = (group: Record.ReadonlyRecord<string, number>, code: number, { description, ...call }: Call): PlatformError.PlatformError => {
        const name = Option.map(
            Record.findFirst(group, (member) => member === code),
            ([held]) => held,
        );
        const label = `${Option.getOrElse(name, () => code)}`;
        const failure = { ...call, description: UndefinedOr.match(description, { onUndefined: () => label, onDefined: (text) => `${text} (${label})` }) };
        return Option.match(
            Option.flatMap(name, (held) => Record.get(ERROR_TAGS, held)),
            { onNone: () => systemError({ ...failure, code: Option.getOrUndefined(name) })(), onSome: (_tag) => PlatformError.systemError({ ...failure, _tag }) },
        );
    };

    // --- [DECODING]

    static readonly isDictionary = <Leaf>(value: PropertyList<Leaf>): value is Record.ReadonlyRecord<string, PropertyList<Leaf>> => Predicate.isObject(value) && Object.getPrototypeOf(value) === Object.prototype;
    static readonly decodeStruct =
        <Fields extends Record.ReadonlyRecord<string, Field>>(fields: Fields) =>
        (record: Uint8Array) => {
            const view = new DataView(record.buffer, record.byteOffset, record.byteLength);
            return Struct.map(
                fields,
                Struct.lambda<Read>((field) => READERS[field.type](view, field)),
            );
        };
    static readonly decodeStructs = <Fields extends Record.ReadonlyRecord<string, Field>>({ size, fields }: { readonly size: number; readonly fields: Fields }) => {
        const decode = Ffi.decodeStruct(fields);
        return (rows: Buffer) =>
            Array.allocate(rows.length / size)
                .keys()
                .map((row) => decode(rows.subarray(row * size)))
                .toArray();
    };
    static readonly readRows = <E, R>(size: number, ask: (area: Buffer | null) => Effect.Effect<number, E, R>): Effect.Effect<Buffer, E, R> =>
        ask(null).pipe(
            Effect.map((held) => Buffer.alloc(held + size)),
            Effect.flatMap((area) => Effect.flatMap(ask(area), (written) => (area.length - written < size ? Ffi.readRows(size, ask) : Effect.succeed(area.subarray(0, written))))),
        );
    static readonly decodeEnum = <const Name extends string, Value extends number | string>(group: Record.ReadonlyRecord<Name, Value>, value: [NoInfer<Value>] extends [number] ? number : [NoInfer<Value>] extends [string] ? string : never, call: Call): Effect.Effect<Name, PlatformError.PlatformError> =>
        Record.findFirst(group, (member) => Object.is(member, value)).pipe(
            Option.map(([name]) => name),
            Effect.fromOption(() => Ffi.invalidError(call, `${value} matches none of ${new Format({ locales: 'en' }).list(Record.keys(group), { type: 'disjunction' })}`)),
        );
    static readonly encodeFlags = <const Name extends string>(group: Record.ReadonlyRecord<Name, number>, members: readonly NoInfer<Name>[]) => members.map((member) => group[member]).reduce((bits, flag) => bits | flag, 0) >>> 0;
    static readonly decodeFlags = <const Name extends string>(group: Record.ReadonlyRecord<Name, number>, bits: number | bigint): readonly (Name | number)[] => {
        const value = Predicate.isBigInt(bits) ? BigInt.asUintN(64, bits) : BigInt(bits >>> 0);
        const named = Record.keys(group).filter((name) => group[name] !== 0 && (value & BigInt(group[name])) === BigInt(group[name]));
        return [
            ...named,
            ...Array.unfold(
                Array.reduce(named, value, (rest, name) => rest & ~BigInt(group[name])),
                (rest) => Option.map(Option.liftPredicate(rest & -rest, Predicate.isTruthy), (lowest) => [Number(lowest), rest & ~lowest] as const),
            ),
        ];
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ffi };
