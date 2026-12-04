import { Array, Context, DateTime, Duration, Effect, Layer, Option, pipe } from 'effect';
import { DarwinFfi } from '#/ffi';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CF = { kCFStringEncodingUTF8: 0x08_00_01_00, kCFNumberDoubleType: 13, kCFURLPOSIXPathStyle: 0 } as const;

// --- [SERVICES] ------------------------------------------------------------------------

class CoreFoundation extends Context.Service<CoreFoundation>()('@rasm/darwin/core-foundation/CoreFoundation', {
    make: Effect.gen(function* () {
        const { ffi, lib, native, encoder, decoder } = yield* DarwinFfi;
        const epoch = ffi.getFloat64(lib.getSymbol('kCFAbsoluteTimeIntervalSince1970'));
        const withCF = <A>(ref: bigint, read: (owned: bigint) => A): A => {
            try {
                return read(ref);
            } finally {
                if (ref !== 0n) {
                    native.CFRelease(ref);
                }
            }
        };
        const released =
            <A>(read: (ref: bigint) => A) =>
            (owned: bigint) =>
                Option.liftPredicate(owned, (ref) => ref !== 0n).pipe(Option.map((ref) => withCF(ref, read)));
        const created = (text: string) => native.CFStringCreateWithCString(null, text, CF.kCFStringEncodingUTF8);
        const bytes = (data: bigint) => {
            const length = Number(native.CFDataGetLength(data));
            const pointer = length > 0 ? native.CFDataGetBytePtr(data) : 0n;
            return pointer === 0n ? new Uint8Array() : ffi.toBuffer(pointer, length);
        };
        const text = (string: bigint) => (string === 0n ? '' : withCF(native.CFStringCreateExternalRepresentation(null, string, CF.kCFStringEncodingUTF8, 0), (encoded) => (encoded === 0n ? '' : decoder.decode(bytes(encoded)))));
        const value = (ref: bigint): unknown => (ref === 0n ? undefined : readers.get(native.CFGetTypeID(ref))?.(ref));
        const readers: ReadonlyMap<bigint, (ref: bigint) => unknown> = new Map<bigint, (ref: bigint) => unknown>([
            [native.CFStringGetTypeID(), text],
            [
                native.CFNumberGetTypeID(),
                (number) => {
                    const held = new Float64Array(1);
                    native.CFNumberGetValue(number, CF.kCFNumberDoubleType, held);
                    return held[0] ?? 0;
                },
            ],
            [native.CFBooleanGetTypeID(), (boolean) => native.CFBooleanGetValue(boolean) === 1],
            [native.CFDateGetTypeID(), (date) => Duration.seconds(native.CFDateGetAbsoluteTime(date) + epoch).pipe(Duration.toMillis, DateTime.makeUnsafe)],
            [native.CFDataGetTypeID(), bytes],
            [native.CFArrayGetTypeID(), (array) => globalThis.Array.from({ length: Number(native.CFArrayGetCount(array)) }, (_, index) => value(native.CFArrayGetValueAtIndex(array, index)))],
            [
                native.CFDictionaryGetTypeID(),
                (dictionary) => {
                    const count = Number(native.CFDictionaryGetCount(dictionary));
                    if (count <= 0) {
                        return {};
                    }
                    const [keys, values] = [new BigUint64Array(count), new BigUint64Array(count)];
                    native.CFDictionaryGetKeysAndValues(dictionary, keys, values);
                    return Object.fromEntries(Array.zipWith(keys, values, (key, entry) => [text(key), value(entry)] as const));
                },
            ],
        ]);
        const bundle = (path: string) =>
            Effect.sync(() => {
                const representation = encoder.encode(path);
                const opened = pipe(
                    native.CFURLCreateFromFileSystemRepresentation(null, representation, representation.byteLength, 1),
                    released((url) => native.CFBundleCreate(null, url)),
                    Option.flatMap(released((held) => ({ info: value(native.CFBundleGetInfoDictionary(held)), url: native.CFBundleCopyExecutableURL(held) }))),
                );
                const executable = opened.pipe(
                    Option.flatMap(({ url }) => released(native.CFURLCopyAbsoluteURL)(url)),
                    Option.flatMap(released((url) => native.CFURLCopyFileSystemPath(url, CF.kCFURLPOSIXPathStyle))),
                    Option.flatMap(released(text)),
                );
                return Option.all({ info: Option.map(opened, ({ info }) => info), executable });
            });
        const propertyList = (data: Uint8Array) =>
            Effect.sync(() =>
                pipe(
                    native.CFDataCreate(null, data, data.byteLength),
                    released((wrapped) => native.CFPropertyListCreateWithData(null, wrapped, 0, null, null)),
                    Option.flatMap(released(value)),
                ),
            );
        const preference = (domain: string, key: string) =>
            Effect.sync(() => {
                const [named, owner] = [created(key), created(domain)];
                try {
                    return named === 0n || owner === 0n ? Option.none() : released(value)(native.CFPreferencesCopyAppValue(named, owner));
                } finally {
                    if (owner !== 0n) {
                        native.CFRelease(owner);
                    }
                    if (named !== 0n) {
                        native.CFRelease(named);
                    }
                }
            });
        return { bundle, propertyList, preference };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(DarwinFfi.layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CoreFoundation };
