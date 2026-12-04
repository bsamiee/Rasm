import { Buffer } from 'node:buffer';
import { Array, Context, DateTime, Duration, Effect, Layer, Option, PlatformError } from 'effect';
import { DarwinFfi } from '#/ffi';
import sdk from '#/sdk.json' with { type: 'json' };

// --- [SERVICES] ------------------------------------------------------------------------

class CoreFoundation extends Context.Service<CoreFoundation>()('@rasm/darwin/core-foundation/CoreFoundation', {
    make: Effect.gen(function* () {
        const { ffi, lib, native } = yield* DarwinFfi;
        const { kCFStringEncodingUTF8, kCFStringEncodingUTF16LE, kCFNumberFloat64Type, kCFNumberSInt64Type, kCFCompareGreaterThan, kCFURLPOSIXPathStyle, kCFPropertyListImmutable } = sdk.constants;
        const epoch = ffi.getFloat64(lib.getSymbol('kCFAbsoluteTimeIntervalSince1970'));
        const zero = yield* Effect.acquireRelease(
            Effect.sync(() => native.CFNumberCreate(null, kCFNumberSInt64Type, BigInt64Array.of(0n))),
            (number) => Effect.sync(() => native.CFRelease(number)),
        );
        const readOwned = <A>(use: (own: (ref: bigint) => Option.Option<bigint>) => A) =>
            Effect.sync(() => {
                using stack = new DisposableStack();
                return use((ref) => (ref === 0n ? Option.none() : Option.some(stack.adopt(ref, native.CFRelease))));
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
        const readValue = (ref: bigint): unknown => (ref === 0n ? undefined : readers.get(native.CFGetTypeID(ref))?.(ref));
        const readers: ReadonlyMap<bigint, (ref: bigint) => unknown> = new Map<bigint, (ref: bigint) => unknown>([
            [native.CFStringGetTypeID(), readString],
            [native.CFNumberGetTypeID(), readNumber],
            [native.CFBooleanGetTypeID(), (boolean) => native.CFBooleanGetValue(boolean) === 1],
            [native.CFDateGetTypeID(), (date) => Duration.seconds(native.CFDateGetAbsoluteTime(date) + epoch).pipe(Duration.toMillis, DateTime.makeUnsafe)],
            [native.CFDataGetTypeID(), readData],
            [native.CFArrayGetTypeID(), (array) => globalThis.Array.from({ length: Number(native.CFArrayGetCount(array)) }, (_, index) => readValue(native.CFArrayGetValueAtIndex(array, index)))],
            [
                native.CFDictionaryGetTypeID(),
                (dictionary) => {
                    const count = Number(native.CFDictionaryGetCount(dictionary));
                    if (count <= 0) {
                        return {};
                    }
                    const keys = new BigUint64Array(count);
                    const values = new BigUint64Array(count);
                    native.CFDictionaryGetKeysAndValues(dictionary, keys, values);
                    return Object.fromEntries(Array.zipWith(keys, values, (key, entry) => [readString(key), readValue(entry)] as const));
                },
            ],
        ]);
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
        const decodePropertyList = (data: Uint8Array): Effect.Effect<unknown, PlatformError.PlatformError> =>
            Effect.suspend(() => {
                using stack = new DisposableStack();
                const error = new BigUint64Array(1);
                const list = native.CFPropertyListCreateWithData(null, stack.adopt(native.CFDataCreate(null, data, data.byteLength), native.CFRelease), kCFPropertyListImmutable, null, error);
                const [refusal = 0n] = error;
                return list === 0n
                    ? PlatformError.systemError({
                          _tag: 'InvalidData',
                          module: CoreFoundation.key,
                          method: 'decodePropertyList',
                          syscall: 'CFPropertyListCreateWithData',
                          description: refusal === 0n ? undefined : readString(stack.adopt(native.CFErrorCopyDescription(stack.adopt(refusal, native.CFRelease)), native.CFRelease)),
                      })
                    : Effect.succeed(readValue(stack.adopt(list, native.CFRelease)));
            });
        const readPreference = (domain: string, key: string) =>
            readOwned((own) =>
                Option.all([own(native.CFStringCreateWithCString(null, key, kCFStringEncodingUTF8)), own(native.CFStringCreateWithCString(null, domain, kCFStringEncodingUTF8))]).pipe(
                    Option.flatMap(([named, owner]) => own(native.CFPreferencesCopyAppValue(named, owner))),
                    Option.map(readValue),
                ),
            );
        return { readBundle, decodePropertyList, readPreference };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(DarwinFfi.layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CoreFoundation };
