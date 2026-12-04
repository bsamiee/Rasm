import { Buffer } from 'node:buffer';
import { X509Certificate } from 'node:crypto';
import { Array, Context, DateTime, Effect, Layer, Option, PlatformError, Predicate, Record, Result } from 'effect';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type PropertyList<Leaf = never> = string | number | bigint | boolean | Uint8Array | DateTime.DateTime | Leaf | readonly PropertyList<Leaf>[] | { readonly [key: string]: PropertyList<Leaf> };
type Value = PropertyList<URL | X509Certificate>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MIN_INT64 = -(2n ** 63n);
const MAX_UINT64 = 2n ** 64n - 1n;

// --- [SERVICES] ------------------------------------------------------------------------

class CoreFoundation extends Context.Service<CoreFoundation>()('@rasm/darwin/core-foundation/CoreFoundation', {
    make: Effect.gen(function* () {
        const { ffi, native, symbols, send, readCFString, describeCFError } = yield* Ffi;
        const { kCFStringEncodingUTF16LE, kCFNumberFloat64Type, kCFNumberSInt64Type, kCFCompareGreaterThan, kCFURLPOSIXPathStyle, kCFPropertyListImmutable, kCFAbsoluteTimeIntervalSince1970: epoch, errSecSuccess } = sdk.constants;
        const booleanTrue = ffi.getUint64(symbols.kCFBooleanTrue);
        const booleanFalse = ffi.getUint64(symbols.kCFBooleanFalse);
        const arrayCallbacks = symbols.kCFTypeArrayCallBacks;
        const dictionaryKeyCallbacks = symbols.kCFTypeDictionaryKeyCallBacks;
        const dictionaryValueCallbacks = symbols.kCFTypeDictionaryValueCallBacks;
        const dictionaryType = native.CFDictionaryGetTypeID();
        const zero = yield* Effect.acquireRelease(
            Effect.suspend((): Effect.Effect<bigint, PlatformError.PlatformError> => {
                const ref = native.CFNumberCreate(null, kCFNumberSInt64Type, BigInt64Array.of(0n));
                return ref === 0n ? PlatformError.systemError({ _tag: 'Unknown', module: CoreFoundation.key, method: 'make', syscall: 'CFNumberCreate', description: 'CoreFoundation returned a null reference' }) : Effect.succeed(ref);
            }),
            (number) => Effect.sync(() => native.CFRelease(number)),
        );
        const readData = (data: bigint) => {
            const length = Number(native.CFDataGetLength(data));
            return length > 0 ? ffi.toBuffer(native.CFDataGetBytePtr(data), length) : Buffer.alloc(0);
        };
        const readNumber = (number: bigint): number | bigint => {
            if (native.CFNumberIsFloatType(number) === 1) {
                const real = new Float64Array(1);
                native.CFNumberGetValue(number, kCFNumberFloat64Type, real);
                const [value = 0] = real;
                return value;
            }
            const integer = new BigInt64Array(1);
            native.CFNumberGetValue(number, kCFNumberSInt64Type, integer);
            const [low = 0n] = integer;
            const held = low < 0n && native.CFNumberCompare(number, zero, null) === BigInt(kCFCompareGreaterThan) ? BigInt.asUintN(64, low) : low;
            return Number.isSafeInteger(Number(held)) ? Number(held) : held;
        };
        const readCopied = <A>(copied: bigint, read: (owned: bigint) => Option.Option<A>): Option.Option<A> => {
            if (copied === 0n) {
                return Option.none();
            }
            using stack = new DisposableStack();
            return read(stack.adopt(copied, native.CFRelease));
        };
        const isKey = Predicate.or(Predicate.or(Predicate.isString, Predicate.isNumber), Predicate.isBigInt);
        const readRecord = (dictionary: bigint): Record.ReadonlyRecord<string, Value> => {
            const count = Number(native.CFDictionaryGetCount(dictionary));
            if (count === 0) {
                return {};
            }
            const keys = new BigUint64Array(count);
            const values = new BigUint64Array(count);
            native.CFDictionaryGetKeysAndValues(dictionary, keys, values);
            return Record.fromEntries(
                Array.filterMap(keys, (keyRef, index) => {
                    const key = readValue(keyRef).pipe(Option.filter(isKey));
                    const entry = readValue(values[index] ?? 0n);
                    return Option.isSome(key) && Option.isSome(entry) ? Result.succeed([String(key.value), entry.value] as const) : Result.failVoid;
                }),
            );
        };
        const readers: ReadonlyMap<bigint, (ref: bigint) => Option.Option<Value>> = new Map([
            [native.CFStringGetTypeID(), (ref) => Option.some(readCFString(ref))],
            [native.CFNumberGetTypeID(), (ref) => Option.some(readNumber(ref))],
            [native.CFBooleanGetTypeID(), (boolean) => Option.some(native.CFBooleanGetValue(boolean) === 1)],
            [native.CFDateGetTypeID(), (date) => DateTime.make(Math.round((native.CFDateGetAbsoluteTime(date) + epoch) * 1000))],
            [native.CFDataGetTypeID(), (ref) => Option.some(readData(ref))],
            [native.CFURLGetTypeID(), (url) => readCopied(native.CFURLCopyAbsoluteURL(url), (absolute) => Option.fromNullishOr(URL.parse(readCFString(native.CFURLGetString(absolute)))))],
            [native.SecCertificateGetTypeID(), (certificate) => readCopied(native.SecCertificateCopyData(certificate), (data) => parseCertificate(readData(data)))],
            [
                native.SecRequirementGetTypeID(),
                (requirement) => {
                    const text = new BigUint64Array(1);
                    const status = native.SecRequirementCopyString(requirement, 0, text);
                    return status === errSecSuccess ? readCopied(text[0] ?? 0n, (owned) => Option.some(readCFString(owned))) : Option.none();
                },
            ],
            [native.SecTrustGetTypeID(), (trust) => readCopied(native.SecTrustCopyCertificateChain(trust), readValue)],
            [
                native.CFArrayGetTypeID(),
                (array) => {
                    const count = Number(native.CFArrayGetCount(array));
                    return Option.some(count > 0 ? Array.getSomes(Array.makeBy(count, (index) => readValue(native.CFArrayGetValueAtIndex(array, index)))) : []);
                },
            ],
            [dictionaryType, (dictionary) => Option.some(readRecord(dictionary))],
        ]);
        const readValue = (ref: bigint): Option.Option<Value> => {
            if (ref === 0n) {
                return Option.none();
            }
            const reader = readers.get(native.CFGetTypeID(ref));
            return reader === undefined ? Option.none() : reader(ref);
        };
        const readDictionary = <const Name extends string>(ref: bigint, keys: Record.ReadonlyRecord<Name, string>, call: Parameters<Ffi['Service']['failPosix']>[0]) =>
            Effect.suspend(() => (ref === 0n || native.CFGetTypeID(ref) !== dictionaryType ? PlatformError.systemError({ _tag: 'InvalidData', ...call, description: 'returned no CFDictionary' }) : Effect.succeed(renameKeys(readRecord(ref), keys))));
        const adoptRef = (ref: bigint, stack: DisposableStack, method: string, syscall: string): Result.Result<bigint, PlatformError.PlatformError> =>
            ref === 0n ? Result.fail(PlatformError.systemError({ _tag: 'Unknown', module: CoreFoundation.key, method, syscall, description: 'CoreFoundation returned a null reference' })) : Result.succeed(stack.adopt(ref, native.CFRelease));
        const createString = (text: string, stack: DisposableStack, method: string) => {
            const units = Buffer.from(text, 'utf16le');
            return adoptRef(native.CFStringCreateWithBytes(null, units, units.byteLength, kCFStringEncodingUTF16LE, 0), stack, method, 'CFStringCreateWithBytes');
        };
        const createValue = (value: PropertyList, stack: DisposableStack): Result.Result<bigint, PlatformError.PlatformError> => {
            if (Predicate.isString(value)) {
                return createString(value, stack, 'createValue');
            }
            if (Predicate.isBoolean(value)) {
                return adoptRef(native.CFRetain(value ? booleanTrue : booleanFalse), stack, 'createValue', 'CFRetain');
            }
            if (Predicate.isBigInt(value)) {
                if (BigInt.asIntN(64, value) === value) {
                    return adoptRef(native.CFNumberCreate(null, kCFNumberSInt64Type, BigInt64Array.of(value)), stack, 'createValue', 'CFNumberCreate');
                }
                if (BigInt.asUintN(64, value) === value) {
                    return adoptRef(send['initWithUnsignedLongLong:'](send['NSNumber.alloc'](), value), stack, 'createValue', 'NSNumber.initWithUnsignedLongLong:');
                }
                return Result.fail(PlatformError.badArgument({ module: CoreFoundation.key, method: 'createValue', description: `${value} lies outside ${MIN_INT64} to ${MAX_UINT64}` }));
            }
            if (Predicate.isNumber(value)) {
                return adoptRef(Number.isSafeInteger(value) ? native.CFNumberCreate(null, kCFNumberSInt64Type, BigInt64Array.of(BigInt(value))) : native.CFNumberCreate(null, kCFNumberFloat64Type, Float64Array.of(value)), stack, 'createValue', 'CFNumberCreate');
            }
            if (Predicate.isUint8Array(value)) {
                return adoptRef(native.CFDataCreate(null, value, value.byteLength), stack, 'createValue', 'CFDataCreate');
            }
            if (DateTime.isDateTime(value)) {
                return adoptRef(native.CFDateCreate(null, (DateTime.toEpochMillis(value) - epoch * 1000) / 1000), stack, 'createValue', 'CFDateCreate');
            }
            if (Array.isArray<PropertyList>(value)) {
                return Result.all(Array.map(value, (item) => createValue(item, stack))).pipe(Result.flatMap((refs) => adoptRef(native.CFArrayCreate(null, BigUint64Array.from(refs), refs.length, arrayCallbacks), stack, 'createValue', 'CFArrayCreate')));
            }
            const pairs = Record.toEntries(value);
            return Result.all([Result.all(Array.map(pairs, ([key]) => createString(key, stack, 'createValue'))), Result.all(Array.map(pairs, ([, entry]) => createValue(entry, stack)))]).pipe(
                Result.flatMap(([keys, values]) => adoptRef(native.CFDictionaryCreate(null, BigUint64Array.from(keys), BigUint64Array.from(values), pairs.length, dictionaryKeyCallbacks, dictionaryValueCallbacks), stack, 'createValue', 'CFDictionaryCreate')),
            );
        };
        const readBundle = (path: string) =>
            Effect.sync((): Option.Option<{ readonly info: Value; readonly executable: string }> => {
                using stack = new DisposableStack();
                const representation = Buffer.from(path);
                const bundleUrl = native.CFURLCreateFromFileSystemRepresentation(null, representation, representation.byteLength, 1);
                if (bundleUrl === 0n) {
                    return Option.none();
                }
                const bundle = native.CFBundleCreate(null, stack.adopt(bundleUrl, native.CFRelease));
                if (bundle === 0n) {
                    return Option.none();
                }
                const info = readValue(native.CFBundleGetInfoDictionary(stack.adopt(bundle, native.CFRelease)));
                if (Option.isNone(info)) {
                    return Option.none();
                }
                const executableUrl = native.CFBundleCopyExecutableURL(bundle);
                if (executableUrl === 0n) {
                    return Option.none();
                }
                const absoluteUrl = native.CFURLCopyAbsoluteURL(stack.adopt(executableUrl, native.CFRelease));
                if (absoluteUrl === 0n) {
                    return Option.none();
                }
                const posixPath = native.CFURLCopyFileSystemPath(stack.adopt(absoluteUrl, native.CFRelease), kCFURLPOSIXPathStyle);
                if (posixPath === 0n) {
                    return Option.none();
                }
                return Option.some({ info: info.value, executable: readCFString(stack.adopt(posixPath, native.CFRelease)) });
            });
        const decodePropertyList = (data: Uint8Array): Effect.Effect<Value, PlatformError.PlatformError> =>
            Effect.suspend(() => {
                using stack = new DisposableStack();
                const bytes = adoptRef(native.CFDataCreate(null, data, data.byteLength), stack, 'decodePropertyList', 'CFDataCreate');
                if (Result.isFailure(bytes)) {
                    return bytes.failure;
                }
                const error = new BigUint64Array(1);
                const list = native.CFPropertyListCreateWithData(null, bytes.success, kCFPropertyListImmutable, null, error);
                if (list === 0n) {
                    const cfError = error[0] ?? 0n;
                    const description = describeCFError(cfError === 0n ? 0n : stack.adopt(cfError, native.CFRelease));
                    return PlatformError.systemError({
                        _tag: 'InvalidData',
                        module: CoreFoundation.key,
                        method: 'decodePropertyList',
                        syscall: 'CFPropertyListCreateWithData',
                        ...(Option.isSome(description) ? { description: description.value } : {}),
                    });
                }
                const decoded = readValue(stack.adopt(list, native.CFRelease));
                return Option.isSome(decoded) ? Effect.succeed(decoded.value) : PlatformError.systemError({ _tag: 'InvalidData', module: CoreFoundation.key, method: 'decodePropertyList', syscall: 'CFPropertyListCreateWithData', description: 'property list decoded to no supported value' });
            });
        const encodePropertyList = (value: PropertyList, format: keyof typeof sdk.enumerations.CFPropertyListFormat): Effect.Effect<Buffer, PlatformError.PlatformError> =>
            Effect.suspend(() => {
                using stack = new DisposableStack();
                const encoded = createValue(value, stack);
                if (Result.isFailure(encoded)) {
                    return encoded.failure;
                }
                const error = new BigUint64Array(1);
                const data = native.CFPropertyListCreateData(null, encoded.success, sdk.enumerations.CFPropertyListFormat[format], 0n, error);
                if (data === 0n) {
                    const cfError = error[0] ?? 0n;
                    const description = describeCFError(cfError === 0n ? 0n : stack.adopt(cfError, native.CFRelease));
                    return PlatformError.systemError({
                        _tag: 'InvalidData',
                        module: CoreFoundation.key,
                        method: 'encodePropertyList',
                        syscall: 'CFPropertyListCreateData',
                        pathOrDescriptor: format,
                        ...(Option.isSome(description) ? { description: description.value } : {}),
                    });
                }
                return Effect.succeed(readData(stack.adopt(data, native.CFRelease)));
            });
        const readPreference = (domain: string, key: string) =>
            Effect.sync(() => {
                using stack = new DisposableStack();
                const keyRef = createString(key, stack, 'readPreference');
                const domainRef = createString(domain, stack, 'readPreference');
                if (Result.isFailure(keyRef) || Result.isFailure(domainRef)) {
                    return Option.none<Value>();
                }
                const found = native.CFPreferencesCopyAppValue(keyRef.success, domainRef.success);
                return found === 0n ? Option.none() : readValue(stack.adopt(found, native.CFRelease));
            });
        const writePreference = (domain: string, key: string, value: Option.Option<PropertyList>): Effect.Effect<void, PlatformError.PlatformError> =>
            Effect.suspend(() => {
                using stack = new DisposableStack();
                const application = createString(domain, stack, 'writePreference');
                if (Result.isFailure(application)) {
                    return application.failure;
                }
                const keyRef = createString(key, stack, 'writePreference');
                if (Result.isFailure(keyRef)) {
                    return keyRef.failure;
                }
                const held = Option.isSome(value) ? createValue(value.value, stack) : Result.succeed(null);
                if (Result.isFailure(held)) {
                    return held.failure;
                }
                native.CFPreferencesSetAppValue(keyRef.success, held.success, application.success);
                return native.CFPreferencesAppSynchronize(application.success) === 1 ? Effect.void : PlatformError.systemError({ _tag: 'Unknown', module: CoreFoundation.key, method: 'writePreference', syscall: 'CFPreferencesAppSynchronize', pathOrDescriptor: `${domain} ${key}` });
            });
        return { readValue, readDictionary, createValue, readBundle, decodePropertyList, encodePropertyList, readPreference, writePreference };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(Ffi.layer));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseCertificate = Option.liftThrowable((bytes: Buffer) => new X509Certificate(bytes));
const renameKeys = <const Name extends string>(entries: Record.ReadonlyRecord<string, Value>, keys: Record.ReadonlyRecord<Name, string>) => {
    const known = new Set(Record.values(keys));
    const unnamed = Record.fromEntries(Array.filterMap(Record.toEntries(entries), ([raw, value]) => (known.has(raw) ? Result.failVoid : Result.succeed([raw, value] as const))));
    const named = Record.toEntries(keys).reduce<Partial<Record<Name, Value>>>(
        (acc, [name, raw]) =>
            Option.match(Record.get(entries, raw), {
                onNone: () => acc,
                onSome: (value) => ({ ...acc, [name]: value }),
            }),
        {},
    );
    return { ...unnamed, ...named };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CoreFoundation };
