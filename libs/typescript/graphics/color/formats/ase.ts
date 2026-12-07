import { Endian, type ReadonlyUint8Array, addCodecSizePrefix, fixCodecSize, getArrayCodec, getBytesCodec, getConstantCodec, getF32Codec, getHiddenPrefixCodec, getStructCodec, getTupleCodec, getU16Codec, getU32Codec, getUtf8Codec, transformCodec } from '@solana/codecs';
import { Boolean, Bytes, Match, Number, Option, Result, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/error';
import { Palette } from '#/palette';

// --- [TYPES] ---------------------------------------------------------------------------

type DecodeState = Pick<Palette, 'swatches' | 'groups'> & { readonly currentGroup: Option.Option<(typeof Palette.Group)['Type']> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const BLOCK_GROUP_START = 0xc0_01;
const BLOCK_GROUP_END = 0xc0_02;
const BLOCK_COLOR = 0x00_01;

const UTF16_BE_DECODER = new TextDecoder('utf-16be');

const U16_BE = getU16Codec({ endian: Endian.Big });
const U32_BE = getU32Codec({ endian: Endian.Big });
const F32_BE = getF32Codec({ endian: Endian.Big });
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

const Utf16BeZCodec = transformCodec(
    addCodecSizePrefix(
        getBytesCodec(),
        transformCodec(
            U16_BE,
            (byteLength: number) => byteLength / 2,
            (units) => units * 2,
        ),
    ),
    encodeUtf16BeZ,
    (bytes) => UTF16_BE_DECODER.decode(bytes).replace(/\0$/u, ''),
);

const ColorPrefixCodec = getStructCodec([
    ['name', Utf16BeZCodec],
    ['model', fixCodecSize(getUtf8Codec(), 4)],
]);
const Float1Codec = getTupleCodec([F32_BE]);
const Float3Codec = getTupleCodec([F32_BE, F32_BE, F32_BE]);
const Float4Codec = getTupleCodec([F32_BE, F32_BE, F32_BE, F32_BE]);

const FileCodec = getHiddenPrefixCodec(
    getStructCodec([
        ['major', U16_BE],
        ['minor', U16_BE],
        [
            'blocks',
            getArrayCodec(
                getStructCodec([
                    ['type', U16_BE],
                    ['body', addCodecSizePrefix(getBytesCodec(), U32_BE)],
                ]),
                { size: U32_BE, requireSizePrefix: true },
            ),
        ],
    ]),
    [getConstantCodec(getUtf8Codec().encode('ASEF'))],
);

const EMPTY_STATE: DecodeState = { swatches: [], groups: [], currentGroup: Option.none() };

// --- [OPERATIONS] ----------------------------------------------------------------------

const clampUnit = Number.clamp({ minimum: 0, maximum: 1 });

const codecFail = (detail: string, subject: string) => ColorError.of({ _tag: 'Codec', format: 'ase', detail }, subject);

const encodeSwatchBlock = (swatch: (typeof Palette.Swatch)['Type']) => {
    const [model, values] = Palette.Value.match(swatch.value, {
        Color: ({ color }) =>
            Boolean.match(color.space === 'lab', {
                onTrue: () => ['LAB ', Float3Codec.encode([(color.coords[0] ?? 0) / 100, color.coords[1] ?? 0, color.coords[2] ?? 0])] as const,
                onFalse: () => {
                    const srgb = color.to('srgb');
                    return ['RGB ', Float3Codec.encode([srgb.coords[0] ?? 0, srgb.coords[1] ?? 0, srgb.coords[2] ?? 0])] as const;
                },
            }),
        Cmyk: ({ c, m, y, k }) => ['CMYK', Float4Codec.encode([c, m, y, k])] as const,
        Gray: ({ gray }) => ['GRAY', Float1Codec.encode([gray])] as const,
    });
    return {
        type: BLOCK_COLOR,
        body: Bytes.concat([new Uint8Array(ColorPrefixCodec.encode({ name: swatch.name, model })), new Uint8Array(values), new Uint8Array(U16_BE.encode(Palette.Kind.literals.indexOf(swatch.kind)))]),
    };
};

const encode = (palette: Palette): Result.Result<Uint8Array, ColorError> => {
    const blocks = [...palette.swatches.map(encodeSwatchBlock), ...palette.groups.flatMap((group) => [{ type: BLOCK_GROUP_START, body: new Uint8Array(Utf16BeZCodec.encode(group.name)) }, ...group.swatches.map(encodeSwatchBlock), { type: BLOCK_GROUP_END, body: new Uint8Array(0) }])];
    return Result.succeed(new Uint8Array(FileCodec.encode({ major: 1, minor: 0, blocks })));
};

const MODEL_DECODERS = {
    'RGB ': (body: ReadonlyUint8Array, offset: number) => {
        const [[r, g, b], end] = Float3Codec.read(body, offset);
        return [[r, g, b], { _tag: 'Color' as const, color: Color.of('srgb', [r, g, b]) }, end] as const;
    },
    'LAB ': (body: ReadonlyUint8Array, offset: number) => {
        const [[l, a, b], end] = Float3Codec.read(body, offset);
        return [[l, a, b], { _tag: 'Color' as const, color: Color.of('lab', [l * 100, a, b]) }, end] as const;
    },
    CMYK: (body: ReadonlyUint8Array, offset: number) => {
        const [[c, m, y, k], end] = Float4Codec.read(body, offset);
        return [[c, m, y, k], { _tag: 'Cmyk' as const, c: clampUnit(c), m: clampUnit(m), y: clampUnit(y), k: clampUnit(k) }, end] as const;
    },
    GRAY: (body: ReadonlyUint8Array, offset: number) => {
        const [[gray], end] = Float1Codec.read(body, offset);
        return [[gray], { _tag: 'Gray' as const, gray: clampUnit(gray) }, end] as const;
    },
} as const;

const ModelTag = Schema.Literals(Struct.keys(MODEL_DECODERS));

const decodeColorBody = (body: ReadonlyUint8Array, subject: string): Result.Result<(typeof Palette.Swatch)['Type'], ColorError> =>
    Result.gen(function* () {
        const [{ name, model }, valuesOffset] = yield* Result.try({
            try: () => ColorPrefixCodec.read(body, 0),
            catch: codecFail('truncated ASE color block prefix', subject),
        });
        const modelKey = yield* Result.fromOption(Schema.decodeUnknownOption(ModelTag)(model), codecFail(`unsupported ASE color model ${model}`, subject));
        const [channels, value, end] = yield* Result.try({
            try: () => MODEL_DECODERS[modelKey](body, valuesOffset),
            catch: codecFail(`truncated ASE ${model.trim()} channels`, subject),
        });
        yield* Result.filterOrFail(Result.succeed(channels), (items) => items.every(Number.Number.isFinite), codecFail(`non-finite ${model.trim()} components`, subject));
        const [kindCode, finalOffset] = yield* Result.try({
            try: () => U16_BE.read(body, end),
            catch: codecFail('missing ASE swatch kind', subject),
        });
        yield* Result.filterOrFail(Result.succeed(finalOffset), (offset) => offset === body.byteLength, codecFail('unexpected ASE color block length', subject));
        const kind = yield* Result.fromOption(Option.fromUndefinedOr(Palette.Kind.literals[kindCode]), codecFail(`invalid ASE swatch kind ${kindCode}`, subject));
        return Palette.Swatch.make({ name, value, kind });
    });

const stepBlock = (state: DecodeState, block: Readonly<ReturnType<typeof FileCodec.decode>['blocks'][number]>, subject: string): Result.Result<DecodeState, ColorError> =>
    Match.value(block.type).pipe(
        Match.when(BLOCK_GROUP_START, () =>
            Option.match(state.currentGroup, {
                onSome: () => Result.fail(codecFail('nested ASE groups are invalid', subject)()),
                onNone: () =>
                    Result.try({
                        try: () => Utf16BeZCodec.decode(block.body),
                        catch: codecFail('truncated UTF-16BE string', subject),
                    }).pipe(Result.map((name) => ({ ...state, currentGroup: Option.some({ name, swatches: [] }) }))),
            }),
        ),
        Match.when(BLOCK_GROUP_END, () =>
            Option.match(state.currentGroup, {
                onNone: () => Result.fail(codecFail('unmatched ASE group end block', subject)()),
                onSome: (group) => Result.succeed({ ...state, groups: [...state.groups, Palette.Group.make(group)], currentGroup: Option.none() }),
            }),
        ),
        Match.when(BLOCK_COLOR, () =>
            Result.map(decodeColorBody(block.body, subject), (swatch) =>
                Option.match(state.currentGroup, {
                    onNone: () => ({ ...state, swatches: [...state.swatches, swatch] }),
                    onSome: (group) => ({ ...state, currentGroup: Option.some({ ...group, swatches: [...group.swatches, swatch] }) }),
                }),
            ),
        ),
        Match.orElse((type) => Result.fail(codecFail(`unknown ASE block type 0x${type.toString(16)}`, subject)())),
    );

const decode = (bytes: Uint8Array, subject = 'ase'): Result.Result<Palette, ColorError> =>
    Result.gen(function* () {
        const file = yield* Result.try({
            try: () => FileCodec.decode(bytes),
            catch: codecFail('invalid or truncated ASE binary', subject),
        });
        yield* Result.filterOrFail(Result.succeed(file), ({ major, minor }) => major === 1 && minor === 0, codecFail(`unsupported ASE version ${file.major}.${file.minor}`, subject));
        const finalState = yield* file.blocks.reduce<Result.Result<DecodeState, ColorError>>((acc, block) => Result.flatMap(acc, (state) => stepBlock(state, block, subject)), Result.succeed(EMPTY_STATE));
        yield* Option.match(finalState.currentGroup, {
            onNone: () => Result.void,
            onSome: () => Result.fail(codecFail('unclosed ASE group at end of file', subject)()),
        });
        return Palette.make({ groups: finalState.groups, swatches: finalState.swatches });
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ase = {
    encode,
    decode,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ase };
