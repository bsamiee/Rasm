import { Buffer } from 'node:buffer';
import { X509Certificate } from 'node:crypto';
import { Array, Context, DateTime, Effect, Filter, Layer, Match, Option, PlatformError, Predicate, Record, Result } from 'effect';
import { Ffi, ffiLayer } from '#/ffi';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type PropertyList<Leaf = never> = string | number | bigint | boolean | Uint8Array | DateTime.DateTime | Leaf | readonly PropertyList<Leaf>[] | { readonly [key: string]: PropertyList<Leaf> };
type Value = PropertyList<URL | X509Certificate>;

// --- [SERVICES] ------------------------------------------------------------------------

class CoreFoundation extends Context.Service<CoreFoundation>()('@rasm/darwin/frameworks/core-foundation/CoreFoundation', {
    make: Effect.gen(function* () {
        const { ffi, functions, symbols } = yield* Ffi;
        const { kCFStringEncodingUTF16LE, kCFNumberFloat64Type, kCFNumberSInt64Type, kCFURLPOSIXPathStyle, kCFPropertyListImmutable, kCFAbsoluteTimeIntervalSince1970 } = sdk.constants;
        const { darwin_cf_integer_representation_signed, darwin_cf_integer_representation_unsigned } = sdk.enumerations.darwin_cf_integer_representation;
        const dictionaryType = functions.CFDictionaryGetTypeID();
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
        const describe = (error: Option.Option<bigint>) => Option.flatMap(error, (held) => readCopied(functions.CFErrorCopyDescription(held), readString));
        const readRecord = (dictionary: bigint): Record.ReadonlyRecord<string, Value> => {
            const count = Number(functions.CFDictionaryGetCount(dictionary));
            const keys = new BigUint64Array(count);
            const values = new BigUint64Array(count);
            functions.CFDictionaryGetKeysAndValues(dictionary, keys, values);
            return Record.fromEntries(
                Array.filterMap(
                    Array.zip(keys, values),
                    Filter.fromPredicateOption(([key, entry]) => Option.zipWith(readValue(key).pipe(Option.filter(Predicate.or(Predicate.or(Predicate.isString, Predicate.isNumber), Predicate.isBigInt))), readValue(entry), (name, held) => [String(name), held] as const)),
                ),
            );
        };
        const readers: ReadonlyMap<bigint, (ref: bigint) => Option.Option<Value>> = new Map([
            [functions.CFStringGetTypeID(), readString],
            [
                functions.CFNumberGetTypeID(),
                (number) => {
                    const integer = new BigUint64Array(1);
                    const float = new Float64Array(1);
                    return Match.value(functions.darwin_cf_number_read_integer(number, integer)).pipe(
                        Match.when(darwin_cf_integer_representation_signed, () => Option.map(Option.fromNullishOr(integer[0]), (bits) => BigInt.asIntN(64, bits))),
                        Match.when(darwin_cf_integer_representation_unsigned, () => Option.fromNullishOr(integer[0])),
                        Match.orElse(() => (functions.CFNumberGetValue(number, kCFNumberFloat64Type, float) === 0 ? Option.none() : Option.fromNullishOr(float[0]))),
                        Option.map((value) => {
                            const converted = Number(value);
                            return Number.isSafeInteger(converted) ? converted : value;
                        }),
                    );
                },
            ],
            [functions.CFBooleanGetTypeID(), (boolean) => Option.some(functions.CFBooleanGetValue(boolean) !== 0)],
            [functions.CFDateGetTypeID(), (date) => DateTime.make(Math.round((functions.CFDateGetAbsoluteTime(date) + kCFAbsoluteTimeIntervalSince1970) * 1000))],
            [functions.CFDataGetTypeID(), (data) => Option.some(readData(data))],
            [functions.CFURLGetTypeID(), (url) => readCopied(functions.CFURLCopyAbsoluteURL(url), (absolute) => Option.flatMapNullishOr(readString(functions.CFURLGetString(absolute)), (href) => URL.parse(href)))],
            [functions.SecCertificateGetTypeID(), (certificate) => readCopied(functions.SecCertificateCopyData(certificate), (data) => Option.liftThrowable(() => new X509Certificate(readData(data)))())],
            [
                functions.SecRequirementGetTypeID(),
                (requirement) => {
                    const text = new BigUint64Array(1);
                    return Option.flatMap(
                        Option.liftPredicate(functions.SecRequirementCopyString(requirement, 0, text), (status) => status === sdk.enumerations.OSStatus.errSecSuccess),
                        () => readCopied(text[0] ?? 0n, readString),
                    );
                },
            ],
            [functions.SecTrustGetTypeID(), (trust) => readCopied(functions.SecTrustCopyCertificateChain(trust), readValue)],
            [
                functions.CFArrayGetTypeID(),
                (array) =>
                    Option.some(
                        Array.allocate(Number(functions.CFArrayGetCount(array)))
                            .keys()
                            .flatMap((index) => Option.toArray(readValue(functions.CFArrayGetValueAtIndex(array, index))))
                            .toArray(),
                    ),
            ],
            [dictionaryType, (dictionary) => Option.some(readRecord(dictionary))],
        ]);
        const readValue = (ref: bigint): Option.Option<Value> =>
            Option.liftPredicate(ref, Predicate.isTruthy).pipe(
                Option.flatMapNullishOr((held) => readers.get(functions.CFGetTypeID(held))),
                Option.flatMap((read) => read(ref)),
            );
        const createValue = (value: PropertyList, stack: DisposableStack): Result.Result<bigint, PlatformError.PlatformError> =>
            Match.value(value).pipe(
                Match.when(Match.string, (text) => Result.succeed({ syscall: 'CFStringCreateWithBytes', ref: functions.CFStringCreateWithBytes(null, Buffer.from(text, 'utf16le'), text.length * 2, kCFStringEncodingUTF16LE, 0) })),
                Match.when(true, () => Result.succeed({ syscall: 'CFRetain', ref: functions.CFRetain(ffi.getUint64(symbols.kCFBooleanTrue())) })),
                Match.when(false, () => Result.succeed({ syscall: 'CFRetain', ref: functions.CFRetain(ffi.getUint64(symbols.kCFBooleanFalse())) })),
                Match.when(
                    (held: unknown): held is bigint => Predicate.isBigInt(held) && BigInt.asIntN(64, held) === held,
                    (held) => Result.succeed({ syscall: 'CFNumberCreate', ref: functions.CFNumberCreate(null, kCFNumberSInt64Type, BigInt64Array.of(held)) }),
                ),
                Match.when(
                    (held: unknown): held is bigint => Predicate.isBigInt(held) && BigInt.asUintN(64, held) === held,
                    (held) => {
                        const output = new BigUint64Array(1);
                        functions.darwin_cf_number_create_uint64(held, output);
                        return Result.succeed({ syscall: functions.darwin_cf_number_create_uint64.name, ref: output[0] ?? 0n });
                    },
                ),
                Match.when(Match.bigint, (held) => Result.fail<PlatformError.PlatformError>(PlatformError.badArgument({ module: CoreFoundation.key, method: 'createValue', description: `${held} lies outside ${BigInt.asIntN(64, 1n << 63n)} to ${BigInt.asUintN(64, -1n)}` }))),
                Match.when(
                    (held: unknown): held is number => Number.isSafeInteger(held),
                    (held) => Result.succeed({ syscall: 'CFNumberCreate', ref: functions.CFNumberCreate(null, kCFNumberSInt64Type, BigInt64Array.of(BigInt(held))) }),
                ),
                Match.when(Match.number, (held) => Result.succeed({ syscall: 'CFNumberCreate', ref: functions.CFNumberCreate(null, kCFNumberFloat64Type, Float64Array.of(held)) })),
                Match.when(Predicate.isUint8Array, (bytes) => Result.succeed({ syscall: 'CFDataCreate', ref: functions.CFDataCreate(null, bytes, bytes.byteLength) })),
                Match.when(DateTime.isDateTime, (date) => Result.succeed({ syscall: 'CFDateCreate', ref: functions.CFDateCreate(null, (DateTime.toEpochMillis(date) - kCFAbsoluteTimeIntervalSince1970 * 1000) / 1000) })),
                Match.when(Array.isArray<PropertyList>, (items) => Result.all(Array.map(items, (item) => createValue(item, stack))).pipe(Result.map((refs) => ({ syscall: 'CFArrayCreate', ref: functions.CFArrayCreate(null, BigUint64Array.from(refs), refs.length, symbols.kCFTypeArrayCallBacks()) })))),
                Match.orElse((record) =>
                    Result.all([Result.all(Array.map(Record.keys(record), (key) => createValue(key, stack))), Result.all(Array.map(Record.values(record), (entry) => createValue(entry, stack)))]).pipe(
                        Result.map(([keys, values]) => ({ syscall: 'CFDictionaryCreate', ref: functions.CFDictionaryCreate(null, BigUint64Array.from(keys), BigUint64Array.from(values), keys.length, symbols.kCFTypeDictionaryKeyCallBacks(), symbols.kCFTypeDictionaryValueCallBacks()) })),
                    ),
                ),
                Result.flatMap(({ syscall, ref }) => Result.fromOption(adopt(stack, ref), (): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', module: CoreFoundation.key, method: 'createValue', syscall, description: 'CoreFoundation returned a null reference' }))),
            );
        return {
            adopt,
            adoptOrFail: (stack: DisposableStack, ref: bigint, call: Parameters<Ffi['Service']['failPosix']>[0]) => Effect.fromOption(adopt(stack, ref), (): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', ...call, description: 'CoreFoundation returned a null reference' })),
            readValue,
            createValue,
            readDictionary: (ref: bigint, keys: Record.ReadonlyRecord<string, string>, call: Parameters<Ffi['Service']['failPosix']>[0]) => {
                const names: ReadonlyMap<string, string> = new Map(Record.toEntries(keys).map(([name, raw]) => [raw, name] as const));
                return Option.liftPredicate(ref, (held) => held !== 0n && functions.CFGetTypeID(held) === dictionaryType).pipe(
                    Option.map((dictionary) => Record.mapKeys(readRecord(dictionary), (raw) => names.get(raw) ?? raw)),
                    Effect.fromOption(() => PlatformError.systemError({ _tag: 'InvalidData', ...call, description: 'returned no CFDictionary' })),
                );
            },
            readBundle: (path: string) =>
                Effect.sync(() => {
                    using stack = new DisposableStack();
                    return Option.gen(function* () {
                        const bundle = yield* adopt(stack, functions.CFBundleCreate(null, yield* adopt(stack, functions.CFURLCreateFromFileSystemRepresentation(null, Buffer.from(path), Buffer.byteLength(path), 1))));
                        return {
                            info: yield* readValue(functions.CFBundleGetInfoDictionary(bundle)),
                            executable: adopt(stack, functions.CFBundleCopyExecutableURL(bundle)).pipe(
                                Option.flatMap((url) => adopt(stack, functions.CFURLCopyAbsoluteURL(url))),
                                Option.flatMap((absolute) => adopt(stack, functions.CFURLCopyFileSystemPath(absolute, kCFURLPOSIXPathStyle))),
                                Option.flatMap(readString),
                            ),
                        };
                    });
                }),
            decodePropertyList: (data: Uint8Array): Effect.Effect<Value, PlatformError.PlatformError> =>
                Effect.suspend(() => {
                    using stack = new DisposableStack();
                    const error = new BigUint64Array(1);
                    return createValue(data, stack).pipe(
                        Result.flatMap((bytes) =>
                            Result.fromOption(adopt(stack, functions.CFPropertyListCreateWithData(null, bytes, kCFPropertyListImmutable, null, error)), () =>
                                PlatformError.systemError({ _tag: 'InvalidData', module: CoreFoundation.key, method: 'decodePropertyList', syscall: 'CFPropertyListCreateWithData', ...Record.getSomes({ description: describe(adopt(stack, error[0] ?? 0n)) }) }),
                            ),
                        ),
                        Result.flatMap((list) =>
                            Result.fromOption(readValue(list), (): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'InvalidData', module: CoreFoundation.key, method: 'decodePropertyList', syscall: 'CFPropertyListCreateWithData', description: 'property list decoded to no supported value' })),
                        ),
                        Effect.fromResult,
                    );
                }),
            encodePropertyList: (value: PropertyList, format: keyof typeof sdk.enumerations.CFPropertyListFormat): Effect.Effect<Buffer, PlatformError.PlatformError> =>
                Effect.suspend(() => {
                    using stack = new DisposableStack();
                    const error = new BigUint64Array(1);
                    return createValue(value, stack).pipe(
                        Result.flatMap((encoded) =>
                            Result.fromOption(adopt(stack, functions.CFPropertyListCreateData(null, encoded, sdk.enumerations.CFPropertyListFormat[format], 0n, error)), () =>
                                PlatformError.systemError({ _tag: 'InvalidData', module: CoreFoundation.key, method: 'encodePropertyList', syscall: 'CFPropertyListCreateData', pathOrDescriptor: format, ...Record.getSomes({ description: describe(adopt(stack, error[0] ?? 0n)) }) }),
                            ),
                        ),
                        Result.map(readData),
                        Effect.fromResult,
                    );
                }),
            readPreference: (domain: string, key: string) =>
                Effect.sync((): Option.Option<Value> => {
                    using stack = new DisposableStack();
                    return Result.all([createValue(key, stack), createValue(domain, stack)]).pipe(
                        Result.getSuccess,
                        Option.flatMap(([name, application]) => readCopied(functions.CFPreferencesCopyAppValue(name, application), readValue)),
                    );
                }),
            writePreference: (domain: string, key: string, value: Option.Option<PropertyList>): Effect.Effect<void, PlatformError.PlatformError> =>
                Effect.suspend(() => {
                    using stack = new DisposableStack();
                    return Result.all([createValue(domain, stack), createValue(key, stack), Result.transposeMapOption(value, (entry) => createValue(entry, stack))]).pipe(
                        Result.flatMap(([application, name, held]) => {
                            functions.CFPreferencesSetAppValue(name, Option.getOrNull(held), application);
                            return Result.liftPredicate(
                                functions.CFPreferencesAppSynchronize(application),
                                (synchronized) => synchronized !== 0,
                                (): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', module: CoreFoundation.key, method: 'writePreference', syscall: 'CFPreferencesAppSynchronize', pathOrDescriptor: `${domain} ${key}` }),
                            );
                        }),
                        Effect.fromResult,
                        Effect.asVoid,
                    );
                }),
            checkStatus: Effect.fnUntraced(function* (call: Parameters<Ffi['Service']['failPosix']>[0], run: (out: { readonly result: BigUint64Array; readonly error: BigUint64Array }) => number) {
                const stack = yield* Ffi.scopedStack;
                const out = { result: new BigUint64Array(1), error: new BigUint64Array(1) };
                const status = run(out);
                const [result = 0n] = out.result;
                adopt(stack, result);
                return yield* Result.liftPredicate(
                    status,
                    (code) => code === sdk.enumerations.OSStatus.errSecSuccess,
                    (code) => Ffi.failStatus(sdk.enumerations.OSStatus, code, { ...call, ...Record.getSomes({ description: describe(adopt(stack, out.error[0] ?? 0n)).pipe(Option.orElse(() => readCopied(functions.SecCopyErrorMessageString(code, null), readString))) }) }),
                ).pipe(
                    Result.map(() => result),
                    Effect.fromResult,
                );
            }),
        };
    }),
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const coreFoundationLayer = Layer.effect(CoreFoundation, CoreFoundation.make).pipe(Layer.provide(ffiLayer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { CoreFoundation, coreFoundationLayer };
