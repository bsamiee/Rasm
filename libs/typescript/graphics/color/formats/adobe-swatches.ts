import {
    type Codec,
    Endian,
    type FixedSizeCodec,
    addCodecSizePrefix,
    combineCodec,
    containsBytes,
    createCodec,
    createDecoder,
    fixCodecSize,
    getArrayCodec,
    getArrayEncoder,
    getConstantCodec,
    getF32Codec,
    getHiddenPrefixCodec,
    getHiddenSuffixCodec,
    getI16Codec,
    getLiteralUnionCodec,
    getNullableCodec,
    getStructCodec,
    getTupleCodec,
    getTupleEncoder,
    getU16Codec,
    getU32Codec,
    getUnionCodec,
    getUnitCodec,
    getUtf8Codec,
    transformCodec,
    transformEncoder,
} from '@solana/codecs';
import { type ColorSpace, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array, Effect, Function, Number, Option, Result, Schema, SchemaIssue, SchemaTransformation } from 'effect';
import { Color } from '#/color';
import { Palette } from '#/theme/palette';

// --- [VALUES] --------------------------------------------------------------------------

const F32 = getF32Codec({ endian: Endian.Big });

const U16 = getU16Codec({ endian: Endian.Big });

const U32 = getU32Codec({ endian: Endian.Big });

const FULL = 2 ** (8 * U16.fixedSize) - 1;

const OPEN = U16.encode(0xc0_01);

const CLOSE = U16.encode(0xc0_02);

const SIGNATURE = getUtf8Codec().encode('ASEF');

// --- [TYPES] ---------------------------------------------------------------------------

type Channel = FixedSizeCodec<number>;

const { kind, value: Ink } = Palette.Swatch.fields;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

const refuse = (expected: string, cause: unknown, path: readonly number[] = []) => (SchemaIssue.isIssue(cause) ? cause : new SchemaIssue.Pointer(path, new SchemaIssue.InvalidValue({ expected, cause })));

const withExpectation = <A>(expected: string, codec: Codec<A>): Codec<A> => createCodec({ ...codec, read: (bytes, offset) => Result.try({ try: () => codec.read(bytes, offset), catch: (cause) => refuse(expected, cause, [offset]) }).pipe(Result.getOrThrowWith(Function.identity)) });

const optional = <A>(codec: Codec<A>, absent: NoInfer<A>) => transformCodec(getNullableCodec(codec, { prefix: null }), Function.identity<A>, (value) => value ?? absent);

const text = (length: FixedSizeCodec<number | bigint, number>) =>
    transformCodec(
        getArrayCodec(U16, { size: length, requireSizePrefix: true }),
        (string: string) => `${string}\0`.split('').map((unit) => unit.charCodeAt(0)),
        (units) => String.fromCharCode(...units).replace(/\0$/v, ''),
    );

const scaledBetween = (none: number, whole: number, { units = 1, codec = U16 }: { readonly units?: number; readonly codec?: Channel } = {}) =>
    transformCodec(
        codec,
        (value: number) => Math.round(none + (value / units) * (whole - none)),
        (stored) => 0 + ((stored - none) / (whole - none)) * units,
    );

const inkCodec = <Model>(model: FixedSizeCodec<Model>, colors: Array.NonEmptyReadonlyArray<readonly [model: Model, space: ColorSpace, channels: readonly [Channel, Channel, Channel]]>, [cmyk, ink]: readonly [model: Model, ink: Channel], [gray, light]: readonly [model: Model, light: Channel]) => {
    const models = [...colors.map(([tag]) => tag), cmyk, gray];
    const withModel = <A>(tag: Model, codec: Codec<A>) =>
        transformCodec(
            getTupleCodec([model, codec]),
            (value: A) => [tag, value] as const,
            ([, value]) => value,
        );
    return getUnionCodec(
        [
            ...colors.map(([tag, space, channels]) =>
                withModel(
                    tag,
                    transformCodec(
                        getTupleCodec(channels),
                        ({ color }: typeof Ink.cases.Color.Type) => color.toGamut({ space }).components(space),
                        (coords) => Ink.cases.Color.make({ color: Color.of(space, coords) }),
                    ),
                ),
            ),
            withModel(
                cmyk,
                transformCodec(
                    getStructCodec([
                        ['c', ink],
                        ['m', ink],
                        ['y', ink],
                        ['k', ink],
                    ]),
                    Function.identity<typeof Ink.cases.Cmyk.Type>,
                    ({ c, m, y, k }) => Ink.cases.Cmyk.make({ c: Color.clampUnit(c), m: Color.clampUnit(m), y: Color.clampUnit(y), k: Color.clampUnit(k) }),
                ),
            ),
            withModel(
                gray,
                transformCodec(getStructCodec([['gray', light]]), Function.identity<typeof Ink.cases.Gray.Type>, (decoded) => Ink.cases.Gray.make({ gray: Color.clampUnit(decoded.gray) })),
            ),
        ],
        Ink.match({
            Color: ({ color }) =>
                Number.max(
                    0,
                    colors.findIndex(([, space]) => space === color.space),
                ),
            Cmyk: () => colors.length,
            Gray: () => colors.length + 1,
        }),
        (bytes, offset) => models.indexOf(model.read(bytes, offset)[0]),
    );
};

// --- [FILES]

const exchangeFile = (): Codec<Palette> => {
    const block = <A>(type: typeof OPEN, body: Codec<A>) => getHiddenPrefixCodec(addCodecSizePrefix(body, U32), [getConstantCodec(type)]);
    const lightness = transformCodec(
        F32,
        (percent: number) => percent / 100,
        (share) => share * 100,
    );
    const swatch = withExpectation(
        'swatch in RGB, Lab, CMYK or gray, or a group of them',
        block(
            U16.encode(0x00_01),
            getStructCodec([
                ['name', text(U16)],
                [
                    'value',
                    inkCodec(
                        transformCodec(fixCodecSize(getUtf8Codec(), 4), Function.identity<string>, (model) => (model === 'GRAY' ? 'Gray' : model)),
                        [
                            ['RGB ', spaces.sRGB, [F32, F32, F32]],
                            ['LAB ', spaces.Lab, [lightness, F32, F32]],
                        ],
                        ['CMYK', F32],
                        ['Gray', F32],
                    ),
                ],
                ['kind', optional(getLiteralUnionCodec(kind.schema.literals, { size: U16 }), 'process')],
            ]),
        ),
    );
    const group = withExpectation(
        'group that closes',
        getHiddenSuffixCodec(
            getStructCodec([
                ['name', block(OPEN, optional(text(U16), ''))],
                ['swatches', getArrayCodec(swatch, { size: { __kind: 'sentinel', sentinel: CLOSE } })],
            ]),
            [addCodecSizePrefix(getUnitCodec(), U32)],
        ),
    );
    const entry = getUnionCodec(
        [swatch, group],
        (entryValue) => ('swatches' in entryValue ? 1 : 0),
        (bytes, offset) => (containsBytes(bytes, OPEN, offset) ? 1 : 0),
    );
    const countBlocks = (entryValue: ReturnType<typeof entry.decode>) => ('swatches' in entryValue ? entryValue.swatches.length + 2 : 1);
    const entries = combineCodec(
        transformEncoder(getTupleEncoder([U32, getArrayEncoder(entry, { size: 'remainder' })]), (entryValues: Parameters<typeof entry.encode>[0][]) => [Number.sumAll(entryValues.map(countBlocks)), entryValues] as const),
        createDecoder({
            read: (bytes, offset) => {
                const [blocks, first] = U32.read(bytes, offset);
                const read = Array.unfold({ left: blocks, position: first }, ({ left, position }) =>
                    Option.map(left > 0 ? Option.some(entry.read(bytes, position)) : Option.none(), ([value, next]) => {
                        const state = { left: left - countBlocks(value), position: next };
                        return [{ value, ...state }, state] as const;
                    }),
                );
                const { left, position } = read.at(-1) ?? { left: blocks, position: first };
                Option.getOrThrowWith(
                    Option.liftPredicate(left, (count) => count === 0),
                    () => refuse(`block count of ${blocks}, as the file states`, undefined, [offset]),
                );
                return [read.map(({ value }) => value), position];
            },
        }),
    );
    return transformCodec(
        getHiddenPrefixCodec(entries, [getConstantCodec(SIGNATURE), getConstantCodec(U32.encode(0x00_01_00_00))]),
        ({ swatches, groups }: Palette) => [...swatches, ...groups.map((paletteGroup) => ({ ...paletteGroup, swatches: [...paletteGroup.swatches] }))],
        (entryValues) => {
            const [groups, swatches] = Array.partition(entryValues, (entryValue) => ('swatches' in entryValue ? Result.succeed(entryValue) : Result.fail(entryValue)));
            return Palette.make({ swatches, groups });
        },
    );
};

const colorFile = (hasNames: boolean): Codec<Palette> => {
    const share = scaledBetween(0, FULL);
    const percent = scaledBetween(0, FULL, { units: 100 });
    const hundredth = scaledBetween(0, 100, { codec: getI16Codec({ endian: Endian.Big }) });
    const hue = transformCodec(scaledBetween(0, FULL, { units: 360 }), constrain, Function.identity<number>);
    const value = inkCodec(
        U16,
        [
            [0, spaces.sRGB, [share, share, share]],
            [1, spaces.HSV, [hue, percent, percent]],
            [7, spaces.Lab, [hundredth, hundredth, hundredth]],
        ],
        [2, scaledBetween(FULL, 0)],
        [8, scaledBetween(10_000, 0)],
    );
    const size = 5 * U16.fixedSize;
    const version = (number: number, name: Codec<string>) =>
        getHiddenPrefixCodec(
            getArrayCodec(
                withExpectation(
                    'swatch in RGB, HSB, Lab, CMYK or gray',
                    getStructCodec([
                        ['value', fixCodecSize(value, size)],
                        ['name', name],
                    ]),
                ),
                { size: U16, requireSizePrefix: true },
            ),
            [getConstantCodec(U16.encode(number))],
        );
    const unnamed = withExpectation('Adobe Swatch Exchange file, or Adobe Color file of version 1 or 2', version(1, transformCodec(getUnitCodec(), Function.constUndefined, Function.constant(''))));
    const titled = version(2, text(U32));
    const sections = combineCodec(
        hasNames ? transformEncoder(getTupleEncoder([unnamed, titled]), (swatches: Parameters<typeof titled.encode>[0]) => [swatches, swatches] as const) : unnamed,
        createDecoder({
            read: (bytes, offset) => {
                const [count = 0] = bytes.length < offset + U32.fixedSize ? [] : U16.read(bytes, offset + U16.fixedSize);
                const section = [offset, offset + U32.fixedSize + count * size].find((position) => containsBytes(bytes, U16.encode(2), position));
                return section === undefined ? unnamed.read(bytes, offset) : titled.read(bytes, section);
            },
        }),
    );
    return transformCodec(
        sections,
        ({ allSwatches }: Palette) => [...allSwatches],
        (swatches) => Palette.make({ swatches }),
    );
};

const AdobeSwatches = ({ format = 'ase', hasNames = true }: { readonly format?: 'ase' | undefined; readonly hasNames?: never } | { readonly format: 'aco'; readonly hasNames?: boolean | undefined } = {}) => {
    const files = { ase: exchangeFile(), aco: colorFile(hasNames) };
    return Schema.Uint8Array.pipe(
        Schema.decodeTo(
            Schema.toType(Palette),
            SchemaTransformation.transformEffect({
                decode: (bytes) => Effect.try({ try: () => files[containsBytes(bytes, SIGNATURE, 0) ? 'ase' : 'aco'].decode(bytes), catch: (cause) => refuse('Adobe Swatch Exchange or Adobe Color file', cause) }),
                encode: (palette) => Effect.try({ try: () => new Uint8Array(files[format].encode(palette)), catch: (cause) => refuse('colors and names an Adobe swatch file holds', cause) }),
            }),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AdobeSwatches };
