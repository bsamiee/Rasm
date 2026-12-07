import { Endian, addCodecSizePrefix, getArrayCodec, getBytesCodec, getConstantCodec, getHiddenPrefixCodec, getStructCodec, getU16Codec, getU32Codec, transformCodec } from '@solana/codecs';
import { Boolean, Bytes, Match, Number, Result } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/error';
import { Palette } from '#/palette';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACO_SPACE_RGB = 0;
const ACO_SPACE_HSB = 1;
const ACO_SPACE_CMYK = 2;
const ACO_SPACE_LAB = 7;
const ACO_SPACE_GRAY = 8;

const U16_MAX = 65_535;
const GRAY_SCALE = 10_000;

const UTF16_BE_DECODER = new TextDecoder('utf-16be');

const U16_BE = getU16Codec({ endian: Endian.Big });
const U32_BE = getU32Codec({ endian: Endian.Big });
const Utf16UnitsBodyCodec = getArrayCodec(U16_BE, { size: 'remainder' });
const encodeUtf16BeZ = (text: string) =>
    new Uint8Array(
        Utf16UnitsBodyCodec.encode([
            ...[...text].flatMap((char) => {
                const cp = char.codePointAt(0) ?? 0;
                return cp <= 0xff_ff ? [cp] : [0xd8_00 + ((cp - 0x01_00_00) >> 10), 0xdc_00 + ((cp - 0x01_00_00) & 0x03_ff)];
            }),
            0,
        ]),
    );

const EntryCodec = getStructCodec([
    ['space', U16_BE],
    ['w', U16_BE],
    ['x', U16_BE],
    ['y', U16_BE],
    ['z', U16_BE],
]);

const Utf16V2NameCodec = transformCodec(
    addCodecSizePrefix(
        getBytesCodec(),
        transformCodec(
            U32_BE,
            (byteLength: number) => byteLength / 2,
            (units) => units * 2,
        ),
    ),
    encodeUtf16BeZ,
    (bytes) => UTF16_BE_DECODER.decode(bytes).replace(/\0$/u, ''),
);

const V1EntriesCodec = getArrayCodec(EntryCodec, { size: U16_BE, requireSizePrefix: true });
const V2EntriesCodec = getArrayCodec(
    getStructCodec([
        ['entry', EntryCodec],
        ['name', Utf16V2NameCodec],
    ]),
    { size: U16_BE, requireSizePrefix: true },
);
const V1SectionCodec = getHiddenPrefixCodec(V1EntriesCodec, [getConstantCodec(U16_BE.encode(1))]);
const V2SectionCodec = getHiddenPrefixCodec(V2EntriesCodec, [getConstantCodec(U16_BE.encode(2))]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const clampUnit = Number.clamp({ minimum: 0, maximum: 1 });
const clampU16 = (value: number) => Math.round(Number.clamp(value, { minimum: 0, maximum: U16_MAX }));
const signedToU16 = (value: number) => Math.round(Number.clamp(value, { minimum: -32_768, maximum: 32_767 })) & 0xff_ff;
const u16ToSigned = (value: number) => (value << 16) >> 16;
const codecFail = (detail: string, subject: string) => ColorError.of({ _tag: 'Codec', format: 'aco', detail }, subject);

const encodeEntry = (swatch: (typeof Palette.Swatch)['Type']) =>
    Palette.Value.match(swatch.value, {
        Color: ({ color }) =>
            Boolean.match(color.space === 'lab', {
                onTrue: () => ({ space: ACO_SPACE_LAB, w: clampU16((color.coords[0] ?? 0) * 100), x: signedToU16((color.coords[1] ?? 0) * 100), y: signedToU16((color.coords[2] ?? 0) * 100), z: 0 }),
                onFalse: () => {
                    const srgb = color.to('srgb');
                    return { space: ACO_SPACE_RGB, w: clampU16((srgb.coords[0] ?? 0) * U16_MAX), x: clampU16((srgb.coords[1] ?? 0) * U16_MAX), y: clampU16((srgb.coords[2] ?? 0) * U16_MAX), z: 0 };
                },
            }),
        Cmyk: ({ c, m, y, k }) => ({ space: ACO_SPACE_CMYK, w: clampU16((1 - c) * U16_MAX), x: clampU16((1 - m) * U16_MAX), y: clampU16((1 - y) * U16_MAX), z: clampU16((1 - k) * U16_MAX) }),
        Gray: ({ gray }) => ({ space: ACO_SPACE_GRAY, w: clampU16(gray * GRAY_SCALE), x: 0, y: 0, z: 0 }),
    });

const decodeSwatch = (entry: Readonly<ReturnType<typeof EntryCodec.decode>>, name: string, subject: string): Result.Result<(typeof Palette.Swatch)['Type'], ColorError> =>
    Match.value(entry.space).pipe(
        Match.when(ACO_SPACE_RGB, () => Result.succeed<(typeof Palette.Value)['Type']>({ _tag: 'Color', color: Color.of('srgb', [entry.w / U16_MAX, entry.x / U16_MAX, entry.y / U16_MAX]) })),
        Match.when(ACO_SPACE_HSB, () => Result.succeed<(typeof Palette.Value)['Type']>({ _tag: 'Color', color: Color.of('hsv', [(entry.w / U16_MAX) * 360, (entry.x / U16_MAX) * 100, (entry.y / U16_MAX) * 100]) })),
        Match.when(ACO_SPACE_CMYK, () => Result.succeed<(typeof Palette.Value)['Type']>({ _tag: 'Cmyk', c: clampUnit(1 - entry.w / U16_MAX), m: clampUnit(1 - entry.x / U16_MAX), y: clampUnit(1 - entry.y / U16_MAX), k: clampUnit(1 - entry.z / U16_MAX) })),
        Match.when(ACO_SPACE_LAB, () => Result.succeed<(typeof Palette.Value)['Type']>({ _tag: 'Color', color: Color.of('lab', [entry.w / 100, u16ToSigned(entry.x) / 100, u16ToSigned(entry.y) / 100]) })),
        Match.when(ACO_SPACE_GRAY, () => Result.succeed<(typeof Palette.Value)['Type']>({ _tag: 'Gray', gray: clampUnit(entry.w / GRAY_SCALE) })),
        Match.orElse((space) => Result.fail(codecFail(`unsupported ACO color space ${space}`, subject)())),
        Result.map((value) => Palette.Swatch.make({ name, value, kind: 'process' })),
    );

const encode = (palette: Palette, options?: { readonly version?: 1 | 2 }): Result.Result<Uint8Array, ColorError> => {
    const swatches = palette.allSwatches;
    return Boolean.match(swatches.length > U16_MAX, {
        onTrue: () => Result.fail(codecFail(`ACO supports at most ${U16_MAX} swatches`, 'aco')()),
        onFalse: () => {
            const entries = swatches.map(encodeEntry);
            const v1 = new Uint8Array(V1SectionCodec.encode(entries));
            return options?.version === 1 ? Result.succeed(v1) : Result.succeed(Bytes.concat([v1, new Uint8Array(V2SectionCodec.encode(entries.map((entry, index) => ({ entry, name: swatches[index]?.name ?? '' }))))]));
        },
    });
};

const decodeV2 = (codec: typeof V2EntriesCodec, bytes: Uint8Array, offset: number, subject: string): Result.Result<Palette, ColorError> =>
    Result.try({
        try: () => codec.read(bytes, offset),
        catch: codecFail('invalid or truncated ACO v2 section', subject),
    }).pipe(Result.flatMap(([entries]) => Result.map(Result.all(entries.map(({ entry, name }) => decodeSwatch(entry, name, subject))), (swatches) => Palette.make({ groups: [], swatches }))));

const decodeV1 = (bytes: Uint8Array, afterVersion: number, subject: string): Result.Result<Palette, ColorError> =>
    Result.gen(function* () {
        const [v1Entries, nextOffset] = yield* Result.try({
            try: () => V1EntriesCodec.read(bytes, afterVersion),
            catch: codecFail('truncated ACO v1 section', subject),
        });
        return yield* Boolean.match(nextOffset < bytes.byteLength, {
            onTrue: () => decodeV2(V2SectionCodec, bytes, nextOffset, subject),
            onFalse: () => Result.map(Result.all(v1Entries.map((entry) => decodeSwatch(entry, '', subject))), (swatches) => Palette.make({ groups: [], swatches })),
        });
    });

const decode = (bytes: Uint8Array, subject = 'aco'): Result.Result<Palette, ColorError> =>
    Result.gen(function* () {
        const [version, afterVersion] = yield* Result.try({
            try: () => U16_BE.read(bytes, 0),
            catch: codecFail('truncated ACO section header', subject),
        });
        return yield* Match.value(version).pipe(
            Match.when(2, () => decodeV2(V2EntriesCodec, bytes, afterVersion, subject)),
            Match.when(1, () => decodeV1(bytes, afterVersion, subject)),
            Match.orElse((unsupported) => Result.fail(codecFail(`unsupported ACO version ${unsupported}`, subject)())),
        );
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Aco = {
    encode,
    decode,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Aco };
