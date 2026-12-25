import { addCodecSizePrefix, Endian, fixCodecSize, getArrayCodec, getConstantCodec, getDiscriminatedUnionCodec, getF32Codec, getHiddenPrefixCodec, getLiteralUnionCodec, getStructCodec, getTupleCodec, getU16Codec, getU32Codec, getUnitCodec, getUtf8Codec, transformCodec } from '@solana/codecs';
import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Function, Match, Number, Option, Schema, SchemaIssue, SchemaTransformation } from 'effect';
import { Color } from '#/color';
import { adobeText } from '#/formats/adobe-text';
import { Palette } from '#/theme/palette';

// --- [VALUES] --------------------------------------------------------------------------

const MODELS = ['RGB ', 'LAB ', 'CMYK', 'Gray'];

const BLOCKS = [0x00_01, 0xc0_01, 0xc0_02];

const { fields } = Palette.Swatch;

const U16 = getU16Codec({ endian: Endian.Big });

const U32 = getU32Codec({ endian: Endian.Big });

const F32 = getF32Codec({ endian: Endian.Big });

const SHARE = transformCodec(F32, Function.identity<number>, Color.clampUnit);

const LIGHTNESS = transformCodec(
    F32,
    (lightness: number) => lightness / 100,
    (share) => share * 100,
);

const INK = getDiscriminatedUnionCodec(
    [
        ['Rgb', getStructCodec([['coords', getTupleCodec([F32, F32, F32])]])],
        ['Lab', getStructCodec([['coords', getTupleCodec([LIGHTNESS, F32, F32])]])],
        [
            'Cmyk',
            getStructCodec([
                ['c', SHARE],
                ['m', SHARE],
                ['y', SHARE],
                ['k', SHARE],
            ]),
        ],
        ['Gray', getStructCodec([['gray', SHARE]])],
    ],
    {
        discriminator: '_tag',
        size: transformCodec(
            fixCodecSize(getUtf8Codec(), 4),
            (index: number | bigint) => Array.getUnsafe(MODELS, Number.Number(index)),
            (model) => MODELS.indexOf(model),
        ),
    },
);

const SWATCH = getStructCodec([
    ['name', adobeText(U16)],
    ['ink', INK],
    ['kind', getLiteralUnionCodec(fields.kind.schema.literals, { size: U16 })],
]);

const BLOCK = getDiscriminatedUnionCodec(
    [
        ['Swatch', getStructCodec([['swatch', addCodecSizePrefix(SWATCH, U32)]])],
        ['Open', getStructCodec([['name', addCodecSizePrefix(adobeText(U16), U32)]])],
        ['Close', getStructCodec([['end', addCodecSizePrefix(getUnitCodec(), U32)]])],
    ],
    {
        discriminator: '_tag',
        size: transformCodec(
            U16,
            (index: number | bigint) => Array.getUnsafe(BLOCKS, Number.Number(index)),
            (type) => BLOCKS.indexOf(type),
        ),
    },
);

const FILE = getHiddenPrefixCodec(getArrayCodec(BLOCK, { size: U32, requireSizePrefix: true }), [getConstantCodec(getUtf8Codec().encode('ASEF')), getConstantCodec(U16.encode(1)), getConstantCodec(U16.encode(0))]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const toSwatch = ({ name, ink, kind }: ReturnType<typeof SWATCH.decode>) =>
    Palette.Swatch.make({ name, kind, value: Match.valueTags(ink, { Rgb: ({ coords }) => fields.value.cases.Color.make({ color: Color.of(spaces.sRGB, coords) }), Lab: ({ coords }) => fields.value.cases.Color.make({ color: Color.of(spaces.Lab, coords) }), Cmyk: Function.identity, Gray: Function.identity }) });

const toBlock = ({ name, value, kind }: ReturnType<typeof toSwatch>) => {
    const ink = fields.value.matchOrElse(value, { Color: ({ color }) => (color.space === spaces.Lab ? ({ _tag: 'Lab', coords: numbers(color) } as const) : ({ _tag: 'Rgb', coords: numbers(color.toGamut({ space: spaces.sRGB })) } as const)) }, (other) => other);
    return { _tag: 'Swatch', swatch: { name, ink, kind } } as const;
};

const numbers = ({ coords: [first, second, third] }: Color) => [first ?? 0, second ?? 0, third ?? 0] as const;

const START: { readonly swatches: Palette['swatches']; readonly groups: Palette['groups']; readonly open: Option.Option<Palette['groups'][number]> } = { swatches: [], groups: [], open: Option.none() };

const assemble = (blocks: ReturnType<typeof FILE.decode>): Option.Option<Palette> =>
    Array.reduce(blocks, Option.some(START), (held, block) =>
        Option.flatMap(held, ({ swatches, groups, open }) =>
            Match.valueTags(block, {
                Swatch: ({ swatch }) => {
                    const next = toSwatch(swatch);
                    return Option.some(Option.match(open, { onNone: () => ({ swatches: [...swatches, next], groups, open }), onSome: (group) => ({ swatches, groups, open: Option.some({ ...group, swatches: [...group.swatches, next] }) }) }));
                },
                Open: ({ name }) => (Option.isNone(open) ? Option.some({ swatches, groups, open: Option.some({ name, swatches: [] }) }) : Option.none()),
                Close: () => Option.map(open, (group) => ({ swatches, groups: [...groups, group], open: Option.none() })),
            }),
        ),
    ).pipe(
        Option.filter(({ open }) => Option.isNone(open)),
        Option.map(({ swatches, groups }) => Palette.make({ swatches, groups })),
    );

const Ase = Schema.Uint8Array.pipe(
    Schema.decodeTo(
        Schema.toType(Palette),
        SchemaTransformation.transformEffect({
            decode: (bytes, options) =>
                Option.liftThrowable(() => FILE.decode(bytes))().pipe(
                    Option.flatMap(assemble),
                    Effect.fromOption,
                    Effect.mapError(() => new SchemaIssue.InvalidValue({ expected: 'Adobe Swatch Exchange file' }, bytes, options)),
                ),
            encode: ({ swatches, groups }) => Effect.sync(() => new Uint8Array(FILE.encode([...swatches.map(toBlock), ...groups.flatMap((group) => [{ _tag: 'Open', name: group.name } as const, ...group.swatches.map(toBlock), { _tag: 'Close', end: undefined } as const])]))),
        }),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ase };
