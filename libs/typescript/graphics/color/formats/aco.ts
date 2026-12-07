import { getArrayCodec, getConstantCodec, getHiddenPrefixCodec, getStructCodec } from '@solana/codecs';
import { Bytes, Match, Number, Result } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/error';
import { Utf16Be } from '#/formats/utf16';
import { Palette } from '#/palette';

// --- [TYPES] ---------------------------------------------------------------------------

type Swatch = Palette['swatches'][number];
type SwatchValue = Swatch['value'];

interface AcoEntry {
    readonly space: number;
    readonly w: number;
    readonly x: number;
    readonly y: number;
    readonly z: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACO_SPACE_RGB = 0;
const ACO_SPACE_HSB = 1;
const ACO_SPACE_CMYK = 2;
const ACO_SPACE_LAB = 7;
const ACO_SPACE_GRAY = 8;
const U16_MAX = 65_535;
const SCALE_10K = 10_000;

const EntryCodec = getStructCodec([
    ['space', Utf16Be.u16],
    ['w', Utf16Be.u16],
    ['x', Utf16Be.u16],
    ['y', Utf16Be.u16],
    ['z', Utf16Be.u16],
]);
const Utf16V2NameCodec = Utf16Be.prefixedZCodec(Utf16Be.u32);
const V1EntriesCodec = getArrayCodec(EntryCodec, { size: Utf16Be.u16, requireSizePrefix: true });
const V2EntriesCodec = getArrayCodec(
    getStructCodec([
        ['entry', EntryCodec],
        ['name', Utf16V2NameCodec],
    ]),
    { size: Utf16Be.u16, requireSizePrefix: true },
);
const V1SectionCodec = getHiddenPrefixCodec(V1EntriesCodec, [getConstantCodec(Utf16Be.u16.encode(1))]);
const V2SectionCodec = getHiddenPrefixCodec(V2EntriesCodec, [getConstantCodec(Utf16Be.u16.encode(2))]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const clampU16 = (value: number) => Math.round(Number.clamp(value, { minimum: 0, maximum: U16_MAX }));
const clamp10k = (value: number) => Math.round(Number.clamp(value, { minimum: 0, maximum: SCALE_10K }));
const signedToU16 = (value: number) => Utf16Be.u16.decode(Utf16Be.i16.encode(Math.round(Number.clamp(value, { minimum: -32_768, maximum: 32_767 }))));
const u16ToSigned = (value: number) => Utf16Be.i16.decode(Utf16Be.u16.encode(value));
const codecFail = (detail: string, subject: string) => ColorError.of({ _tag: 'Codec', format: 'aco', detail }, subject);
const tryRead = <A>(read: () => A, detail: string, subject: string): Result.Result<A, ColorError> => Result.try({ try: read, catch: codecFail(detail, subject) });

const encodeColorEntry = (color: Color): AcoEntry => {
    const srgb = color.space === 'lab' ? color : color.to('srgb');
    return color.space === 'lab'
        ? { space: ACO_SPACE_LAB, w: clamp10k((color.coords[0] ?? 0) * 100), x: signedToU16((color.coords[1] ?? 0) * 100), y: signedToU16((color.coords[2] ?? 0) * 100), z: 0 }
        : { space: ACO_SPACE_RGB, w: clampU16((srgb.coords[0] ?? 0) * U16_MAX), x: clampU16((srgb.coords[1] ?? 0) * U16_MAX), y: clampU16((srgb.coords[2] ?? 0) * U16_MAX), z: 0 };
};

const encodeEntry = (swatch: Swatch): AcoEntry =>
    Palette.Value.match(swatch.value, {
        Color: ({ color }) => encodeColorEntry(color),
        Cmyk: ({ c, m, y, k }) => ({ space: ACO_SPACE_CMYK, w: clampU16((1 - c) * U16_MAX), x: clampU16((1 - m) * U16_MAX), y: clampU16((1 - y) * U16_MAX), z: clampU16((1 - k) * U16_MAX) }),
        Gray: ({ gray }) => ({ space: ACO_SPACE_GRAY, w: clamp10k(gray * SCALE_10K), x: 0, y: 0, z: 0 }),
    });

const decodeSwatch = (entry: AcoEntry, name: string, subject: string): Result.Result<Swatch, ColorError> =>
    Match.value(entry.space).pipe(
        Match.when(ACO_SPACE_RGB, () => Result.succeed<SwatchValue>({ _tag: 'Color', color: Color.of('srgb', [entry.w / U16_MAX, entry.x / U16_MAX, entry.y / U16_MAX]) })),
        Match.when(ACO_SPACE_HSB, () => Result.succeed<SwatchValue>({ _tag: 'Color', color: Color.of('hsv', [(entry.w / U16_MAX) * 360, (entry.x / U16_MAX) * 100, (entry.y / U16_MAX) * 100]) })),
        Match.when(ACO_SPACE_CMYK, () => Result.succeed<SwatchValue>({ _tag: 'Cmyk', c: Color.clampUnit(1 - entry.w / U16_MAX), m: Color.clampUnit(1 - entry.x / U16_MAX), y: Color.clampUnit(1 - entry.y / U16_MAX), k: Color.clampUnit(1 - entry.z / U16_MAX) })),
        Match.when(ACO_SPACE_LAB, () => Result.succeed<SwatchValue>({ _tag: 'Color', color: Color.of('lab', [entry.w / 100, u16ToSigned(entry.x) / 100, u16ToSigned(entry.y) / 100]) })),
        Match.when(ACO_SPACE_GRAY, () => Result.succeed<SwatchValue>({ _tag: 'Gray', gray: Color.clampUnit(entry.w / SCALE_10K) })),
        Match.orElse((space) => Result.fail(codecFail(`unsupported ACO color space ${space}`, subject)())),
        Result.map((value) => Palette.Swatch.make({ name, value, kind: 'process' })),
    );

const encode = (palette: Palette, options?: { readonly version?: 1 | 2 }): Result.Result<Uint8Array, ColorError> =>
    Result.liftPredicate(palette.allSwatches, (swatches) => swatches.length <= U16_MAX, codecFail(`ACO supports at most ${U16_MAX} swatches`, 'aco')).pipe(
        Result.flatMap((swatches) =>
            tryRead(
                () => {
                    const entries = swatches.map(encodeEntry);
                    const v1 = new Uint8Array(V1SectionCodec.encode(entries));
                    return options?.version === 1 ? v1 : Bytes.concat([v1, new Uint8Array(V2SectionCodec.encode(entries.map((entry, i) => ({ entry, name: swatches[i]?.name ?? '' }))))]);
                },
                'failed to encode ACO binary',
                'aco',
            ),
        ),
    );

const decodeV2 = (read: (bytes: Uint8Array, offset: number) => readonly [readonly { readonly entry: AcoEntry; readonly name: string }[], number], bytes: Uint8Array, offset: number, subject: string): Result.Result<Palette, ColorError> =>
    tryRead(() => read(bytes, offset), 'invalid or truncated ACO v2 section', subject).pipe(Result.flatMap(([entries]) => Result.map(Result.all(entries.map(({ entry, name }) => decodeSwatch(entry, name, subject))), (swatches) => Palette.make({ groups: [], swatches }))));

const decodeV1 = (bytes: Uint8Array, afterVersion: number, subject: string): Result.Result<Palette, ColorError> =>
    Result.gen(function* () {
        const [v1Entries, nextOffset] = yield* tryRead(() => V1EntriesCodec.read(bytes, afterVersion), 'truncated ACO v1 section', subject);
        return yield* nextOffset < bytes.byteLength ? decodeV2((data, at) => V2SectionCodec.read(data, at), bytes, nextOffset, subject) : Result.map(Result.all(v1Entries.map((entry) => decodeSwatch(entry, '', subject))), (swatches) => Palette.make({ groups: [], swatches }));
    });

const decode = (bytes: Uint8Array, subject = 'aco'): Result.Result<Palette, ColorError> =>
    Result.gen(function* () {
        const [version, afterVersion] = yield* tryRead(() => Utf16Be.u16.read(bytes, 0), 'truncated ACO section header', subject);
        return yield* Match.value(version).pipe(
            Match.when(2, () => decodeV2((data, at) => V2EntriesCodec.read(data, at), bytes, afterVersion, subject)),
            Match.when(1, () => decodeV1(bytes, afterVersion, subject)),
            Match.orElse((unsupported) => Result.fail(codecFail(`unsupported ACO version ${unsupported}`, subject)())),
        );
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Aco = { encode, decode } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Aco };
