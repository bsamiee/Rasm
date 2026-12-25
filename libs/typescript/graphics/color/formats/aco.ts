import { Endian, fixCodecSize, getArrayCodec, getConstantCodec, getDiscriminatedUnionCodec, getHiddenPrefixCodec, getI16Codec, getStructCodec, getTupleCodec, getU16Codec, getU32Codec, transformCodec } from '@solana/codecs';
import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Function, Match, Number, Schema, SchemaIssue, SchemaTransformation } from 'effect';
import { Color } from '#/color';
import { adobeText } from '#/formats/adobe-text';
import { Palette } from '#/theme/palette';

// --- [VALUES] --------------------------------------------------------------------------

const MODELS = [0, 1, 2, 7, 8];

const { fields } = Palette.Swatch;

const U16 = getU16Codec({ endian: Endian.Big });

const scaled = (codec: typeof U16, units: number) =>
    transformCodec(
        codec,
        (value: number) => Math.round(value * units),
        (stored) => stored / units,
    );

const SHARE = scaled(U16, 2 ** 16 - 1);

const PERCENT = scaled(U16, (2 ** 16 - 1) / 100);

const HUNDREDTH = scaled(getI16Codec({ endian: Endian.Big }), 100);

const COVERAGE = transformCodec(
    SHARE,
    (ink: number) => 1 - ink,
    (paper) => 1 - paper,
);

const INK = fixCodecSize(
    getDiscriminatedUnionCodec(
        [
            ['Rgb', getStructCodec([['coords', getTupleCodec([SHARE, SHARE, SHARE])]])],
            ['Hsb', getStructCodec([['coords', getTupleCodec([scaled(U16, (2 ** 16 - 1) / 360), PERCENT, PERCENT])]])],
            [
                'Cmyk',
                getStructCodec([
                    ['c', COVERAGE],
                    ['m', COVERAGE],
                    ['y', COVERAGE],
                    ['k', COVERAGE],
                ]),
            ],
            ['Lab', getStructCodec([['coords', getTupleCodec([HUNDREDTH, HUNDREDTH, HUNDREDTH])]])],
            ['Gray', getStructCodec([['gray', transformCodec(scaled(U16, 10_000), Function.identity<number>, Color.clampUnit)]])],
        ],
        {
            discriminator: '_tag',
            size: transformCodec(
                U16,
                (index: number | bigint) => Array.getUnsafe(MODELS, Number.Number(index)),
                (code) => MODELS.indexOf(code),
            ),
        },
    ),
    10,
);

const UNNAMED = getHiddenPrefixCodec(getArrayCodec(INK, { size: U16, requireSizePrefix: true }), [getConstantCodec(U16.encode(1))]);

const NAMED = getHiddenPrefixCodec(
    getArrayCodec(
        getStructCodec([
            ['ink', INK],
            ['name', adobeText(getU32Codec({ endian: Endian.Big }))],
        ]),
        { size: U16, requireSizePrefix: true },
    ),
    [getConstantCodec(U16.encode(2))],
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const toSwatch = ({ name, ink }: { readonly name: string; readonly ink: ReturnType<typeof INK.decode> }) =>
    Palette.Swatch.make({
        name,
        value: Match.valueTags(ink, {
            Rgb: ({ coords }) => fields.value.cases.Color.make({ color: Color.of(spaces.sRGB, coords) }),
            Hsb: ({ coords }) => fields.value.cases.Color.make({ color: Color.of(spaces.HSV, coords) }),
            Lab: ({ coords }) => fields.value.cases.Color.make({ color: Color.of(spaces.Lab, coords) }),
            Cmyk: Function.identity,
            Gray: Function.identity,
        }),
    });

const toInk = fields.value.matchOrElse(
    {
        Color: ({ color }) => {
            const _tag = color.space === spaces.HSV ? ('Hsb' as const) : ('Rgb' as const);
            return color.space === spaces.Lab ? ({ _tag: 'Lab', coords: numbers(color) } as const) : { _tag, coords: numbers(_tag === 'Hsb' ? color : color.toGamut({ space: spaces.sRGB })) };
        },
    },
    (ink) => ink,
);

const numbers = ({ coords: [first, second, third] }: Color) => [first ?? 0, second ?? 0, third ?? 0] as const;

const Aco = ({ named = true }: { readonly named?: boolean | undefined } = {}) =>
    Schema.Uint8Array.pipe(
        Schema.decodeTo(
            Schema.toType(Palette),
            SchemaTransformation.transformEffect({
                decode: (bytes, options) =>
                    Effect.try({
                        try: () => {
                            const [inks, offset] = U16.decode(bytes) === 1 ? UNNAMED.read(bytes, 0) : ([[], 0] as const);
                            return Palette.make({ swatches: (offset < bytes.length ? NAMED.decode(bytes, offset) : inks.map((ink) => ({ ink, name: '' }))).map(toSwatch) });
                        },
                        catch: (cause) => new SchemaIssue.InvalidValue({ expected: 'Adobe Color swatch file', cause }, bytes, options),
                    }),
                encode: ({ allSwatches }) =>
                    Effect.sync(() => {
                        const entries = allSwatches.map(({ name, value }) => ({ name, ink: toInk(value) }));
                        return Uint8Array.from([...UNNAMED.encode(entries.map(({ ink }) => ink)), ...(named ? NAMED.encode(entries) : [])]);
                    }),
            }),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Aco };
