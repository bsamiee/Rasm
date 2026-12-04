import { Buffer } from 'node:buffer';
import { X509Certificate } from 'node:crypto';
import { Array, Context, DateTime, Duration, Effect, Layer, Match, Option, PlatformError, Predicate, Record } from 'effect';
import { type Call, DarwinFfi } from '#/ffi';
import sdk from '#/sdk.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

type PropertyList<Leaf = never> = string | number | bigint | boolean | Uint8Array | DateTime.DateTime | Leaf | readonly PropertyList<Leaf>[] | { readonly [key: string]: PropertyList<Leaf> };
type Value = PropertyList<URL | X509Certificate>;

// --- [SERVICES] ------------------------------------------------------------------------

class CoreFoundation extends Context.Service<CoreFoundation>()('@rasm/darwin/core-foundation/CoreFoundation', {
    make: Effect.gen(function* () {
        const { ffi, lib, native } = yield* DarwinFfi;
        const { kCFStringEncodingUTF8, kCFStringEncodingUTF16LE, kCFNumberFloat64Type, kCFNumberSInt64Type, kCFCompareGreaterThan, kCFURLPOSIXPathStyle, kCFPropertyListImmutable, errSecSuccess } = sdk.constants;
        const { errSecItemNotFound, errSecDuplicateItem, errSecAuthFailed, errSecInteractionNotAllowed, errSecMissingEntitlement } = sdk.constants;
        const { errSecCSStaticCodeNotFound, errSecCSNoSuchCode, errSecCSUnsigned, errSecCSSignatureFailed, errSecCSReqFailed } = sdk.constants;
        const tags = new Map<number, PlatformError.SystemErrorTag>([
            [errSecItemNotFound, 'NotFound'],
            [errSecCSStaticCodeNotFound, 'NotFound'],
            [errSecCSNoSuchCode, 'NotFound'],
            [errSecDuplicateItem, 'AlreadyExists'],
            [errSecAuthFailed, 'PermissionDenied'],
            [errSecInteractionNotAllowed, 'PermissionDenied'],
            [errSecMissingEntitlement, 'PermissionDenied'],
            [errSecCSUnsigned, 'InvalidData'],
            [errSecCSSignatureFailed, 'InvalidData'],
            [errSecCSReqFailed, 'InvalidData'],
        ]);
        const epoch = ffi.getFloat64(lib.getSymbol('kCFAbsoluteTimeIntervalSince1970'));
        const zero = yield* Effect.acquireRelease(
            Effect.sync(() => native.CFNumberCreate(null, kCFNumberSInt64Type, BigInt64Array.of(0n))),
            (number) => Effect.sync(() => native.CFRelease(number)),
        );
        const readOwned = <A>(use: (own: (ref: bigint) => Option.Option<bigint>, stack: DisposableStack) => A) =>
            Effect.sync(() => {
                using stack = new DisposableStack();
                return use((ref) => (ref === 0n ? Option.none() : Option.some(stack.adopt(ref, native.CFRelease))), stack);
            });
        const readData = (data: bigint) => {
            const length = Number(native.CFDataGetLength(data));
            return length > 0 ? ffi.toBuffer(native.CFDataGetBytePtr(data), length) : Buffer.alloc(0);
        };
        const readString = (string: bigint) => {
            using stack = new DisposableStack();
            return readData(stack.adopt(native.CFStringCreateExternalRepresentation(null, string, kCFStringEncodingUTF16LE, 0), native.CFRelease)).toString('utf16le');
        };
        const readNumber = (number: bigint) => {
            if (native.CFNumberIsFloatType(number) === 1) {
                const real = new Float64Array(1);
                native.CFNumberGetValue(number, kCFNumberFloat64Type, real);
                return real[0];
            }
            const integer = new BigInt64Array(1);
            native.CFNumberGetValue(number, kCFNumberSInt64Type, integer);
            const [low = 0n] = integer;
            const held = low < 0n && native.CFNumberCompare(number, zero, null) === BigInt(kCFCompareGreaterThan) ? BigInt.asUintN(64, low) : low;
            return Number.isSafeInteger(Number(held)) ? Number(held) : held;
        };
        const readCopied =
            <A>(copy: (ref: bigint) => bigint, read: (copied: bigint) => A) =>
            (ref: bigint) => {
                using stack = new DisposableStack();
                return read(stack.adopt(copy(ref), native.CFRelease));
            };
        const readValue = (ref: bigint): Value | undefined => (ref === 0n ? undefined : readers.get(native.CFGetTypeID(ref))?.(ref));
        const readSymbol = (symbol: string) => readValue(ffi.getUint64(lib.getSymbol(symbol)));
        const isKey = Predicate.or(Predicate.or(Predicate.isString, Predicate.isNumber), Predicate.isBigInt);
        const readRecord = (dictionary: bigint) => {
            const count = Number(native.CFDictionaryGetCount(dictionary));
            const keys = new BigUint64Array(count);
            const values = new BigUint64Array(count);
            native.CFDictionaryGetKeysAndValues(dictionary, keys, values);
            const entries = Array.zipWith(keys, values, (key, entry) => Option.all([Option.liftPredicate(readValue(key), isKey), Option.fromUndefinedOr(readValue(entry))]));
            return Object.fromEntries(Array.getSomes(entries).map(([key, entry]) => [String(key), entry] as const));
        };
        const readers = new Map<bigint, (ref: bigint) => Value | undefined>([
            [native.CFStringGetTypeID(), readString],
            [native.CFNumberGetTypeID(), readNumber],
            [native.CFBooleanGetTypeID(), (boolean) => native.CFBooleanGetValue(boolean) === 1],
            [native.CFDateGetTypeID(), (date) => Duration.seconds(native.CFDateGetAbsoluteTime(date) + epoch).pipe(Duration.toMillis, DateTime.makeUnsafe)],
            [native.CFDataGetTypeID(), readData],
            [native.CFURLGetTypeID(), readCopied(native.CFURLCopyAbsoluteURL, (absolute) => new URL(readString(native.CFURLGetString(absolute))))],
            [native.SecCertificateGetTypeID(), readCopied(native.SecCertificateCopyData, (data) => new X509Certificate(readData(data)))],
            [
                native.SecRequirementGetTypeID(),
                (requirement) => {
                    using stack = new DisposableStack();
                    const text = new BigUint64Array(1);
                    const status = native.SecRequirementCopyString(requirement, 0, text);
                    const [copied = 0n] = text;
                    return status === errSecSuccess ? readString(stack.adopt(copied, native.CFRelease)) : undefined;
                },
            ],
            [native.SecTrustGetTypeID(), readCopied(native.SecTrustCopyCertificateChain, readValue)],
            [native.CFArrayGetTypeID(), (array) => Array.getSomes(globalThis.Array.from({ length: Number(native.CFArrayGetCount(array)) }, (_, index) => Option.fromUndefinedOr(readValue(native.CFArrayGetValueAtIndex(array, index)))))],
            [native.CFDictionaryGetTypeID(), readRecord],
        ]);
        const readDictionary = <const Name extends string>(ref: bigint, keys: Record.ReadonlyRecord<Name, string>, call: Call) => {
            const named = new Set(Record.values(keys));
            return ref !== 0n && native.CFGetTypeID(ref) === native.CFDictionaryGetTypeID()
                ? Effect.sync(() => {
                      const entries = readRecord(ref);
                      const unnamed: Record.ReadonlyRecord<string, Value | undefined> = Record.filter(entries, (_, key) => !named.has(key));
                      return { ...unnamed, ...Record.map(keys, (key) => entries[key]) };
                  })
                : PlatformError.systemError({ _tag: 'InvalidData', ...call, description: 'returned no CFDictionary' });
        };
        const createValue = (value: PropertyList, stack: DisposableStack): bigint =>
            stack.adopt(
                Match.value(value).pipe(
                    Match.when(Predicate.isString, (text) => {
                        const bytes = Buffer.from(text);
                        return native.CFStringCreateWithBytes(null, bytes, bytes.byteLength, kCFStringEncodingUTF8, 0);
                    }),
                    Match.when(Predicate.isBoolean, (flag) => native.CFRetain(ffi.getUint64(lib.getSymbol(flag ? 'kCFBooleanTrue' : 'kCFBooleanFalse')))),
                    Match.when(Predicate.isBigInt, (integer) => native.CFNumberCreate(null, kCFNumberSInt64Type, BigInt64Array.of(integer))),
                    Match.when(Predicate.isNumber, (number) => (Number.isSafeInteger(number) ? native.CFNumberCreate(null, kCFNumberSInt64Type, BigInt64Array.of(BigInt(number))) : native.CFNumberCreate(null, kCFNumberFloat64Type, Float64Array.of(number)))),
                    Match.when(Predicate.isUint8Array, (bytes) => native.CFDataCreate(null, bytes, bytes.byteLength)),
                    Match.when(DateTime.isDateTime, (instant) => native.CFDateCreate(null, DateTime.toEpochMillis(instant) / 1000 - epoch)),
                    Match.when(Array.isArray<PropertyList>, (items) => {
                        const refs = BigUint64Array.from(items, (item) => createValue(item, stack));
                        return native.CFArrayCreate(null, refs, refs.length, lib.getSymbol('kCFTypeArrayCallBacks'));
                    }),
                    Match.orElse((entries) => {
                        const pairs = Record.toEntries(entries);
                        const keys = BigUint64Array.from(pairs, ([key]) => createValue(key, stack));
                        const values = BigUint64Array.from(pairs, ([, entry]) => createValue(entry, stack));
                        return native.CFDictionaryCreate(null, keys, values, pairs.length, lib.getSymbol('kCFTypeDictionaryKeyCallBacks'), lib.getSymbol('kCFTypeDictionaryValueCallBacks'));
                    }),
                ),
                native.CFRelease,
            );
        const describe = (error: bigint) => {
            using stack = new DisposableStack();
            return readString(stack.adopt(native.CFErrorCopyDescription(stack.adopt(error, native.CFRelease)), native.CFRelease));
        };
        const securityRefused = (call: Call, status: number, error = 0n) => {
            using stack = new DisposableStack();
            return PlatformError.systemError({
                _tag: tags.get(status) ?? 'Unknown',
                ...call,
                description: error === 0n ? readString(stack.adopt(native.SecCopyErrorMessageString(status, null), native.CFRelease)) : describe(error),
            });
        };
        const readBundle = (path: string) =>
            readOwned((own) => {
                const representation = Buffer.from(path);
                const opened = own(native.CFURLCreateFromFileSystemRepresentation(null, representation, representation.byteLength, 1)).pipe(Option.flatMap((url) => own(native.CFBundleCreate(null, url))));
                const executable = opened.pipe(
                    Option.flatMap((held) => own(native.CFBundleCopyExecutableURL(held))),
                    Option.flatMap((url) => own(native.CFURLCopyAbsoluteURL(url))),
                    Option.flatMap((url) => own(native.CFURLCopyFileSystemPath(url, kCFURLPOSIXPathStyle))),
                    Option.map(readString),
                );
                return Option.all({ info: Option.map(opened, (held) => readValue(native.CFBundleGetInfoDictionary(held))), executable });
            });
        const decodePropertyList = (data: Uint8Array) =>
            Effect.suspend(() => {
                using stack = new DisposableStack();
                const error = new BigUint64Array(1);
                const list = native.CFPropertyListCreateWithData(null, createValue(data, stack), kCFPropertyListImmutable, null, error);
                const [refusal = 0n] = error;
                return list === 0n ? PlatformError.systemError({ _tag: 'InvalidData', module: CoreFoundation.key, method: 'decodePropertyList', syscall: 'CFPropertyListCreateWithData', description: refusal === 0n ? undefined : describe(refusal) }) : Effect.succeed(readValue(stack.adopt(list, native.CFRelease)));
            });
        const encodePropertyList = (value: PropertyList, format: keyof typeof sdk.enumerations.CFPropertyListFormat): Effect.Effect<Buffer, PlatformError.PlatformError> =>
            Effect.suspend(() => {
                using stack = new DisposableStack();
                const error = new BigUint64Array(1);
                const data = native.CFPropertyListCreateData(null, createValue(value, stack), sdk.enumerations.CFPropertyListFormat[format], 0n, error);
                const [refusal = 0n] = error;
                return data === 0n
                    ? PlatformError.systemError({ _tag: 'InvalidData', module: CoreFoundation.key, method: 'encodePropertyList', syscall: 'CFPropertyListCreateData', pathOrDescriptor: format, description: refusal === 0n ? undefined : describe(refusal) })
                    : Effect.succeed(readData(stack.adopt(data, native.CFRelease)));
            });
        const readPreference = (domain: string, key: string) => readOwned((own, stack) => own(native.CFPreferencesCopyAppValue(createValue(key, stack), createValue(domain, stack))).pipe(Option.map(readValue)));
        const writePreference = (domain: string, key: string, value: Option.Option<PropertyList>) =>
            Effect.suspend(() => {
                using stack = new DisposableStack();
                const application = createValue(domain, stack);
                native.CFPreferencesSetAppValue(createValue(key, stack), Option.getOrNull(Option.map(value, (held) => createValue(held, stack))), application);
                return native.CFPreferencesAppSynchronize(application) === 1 ? Effect.void : PlatformError.systemError({ _tag: 'Unknown', module: CoreFoundation.key, method: 'writePreference', syscall: 'CFPreferencesAppSynchronize', pathOrDescriptor: `${domain} ${key}` });
            });
        return { readValue, readSymbol, readDictionary, createValue, securityRefused, readBundle, decodePropertyList, encodePropertyList, readPreference, writePreference };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(DarwinFfi.layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CoreFoundation, type PropertyList, type Value };
