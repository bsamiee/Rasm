import { Endian, type ReadonlyUint8Array, addCodecSizePrefix, fixCodecSize, getArrayCodec, getBytesCodec, getConstantCodec, getF32Codec, getHiddenPrefixCodec, getStructCodec, getTupleCodec, getUtf8Codec } from '@solana/codecs';
import { Bytes, Match, Number, Option, type Record, Result, Schema } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/error';
import { Utf16Be } from '#/formats/utf16';
import { Palette } from '#/palette';

// --- [TYPES] ---------------------------------------------------------------------------

type Swatch = Palette['swatches'][number];
type SwatchKind = Swatch['kind'];
type SwatchValue = Swatch['value'];
type ModelKey = 'RGB ' | 'LAB ' | 'CMYK' | 'GRAY';
type DecodeState = Pick<Palette, 'swatches' | 'groups'> & { readonly currentGroup: Option.Option<Palette['groups'][number]> };

interface AseBlock {
    readonly type: number;
    readonly body: ReadonlyUint8Array;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const BLOCK_GROUP_START = 0xc0_01;
const BLOCK_GROUP_END = 0xc0_02;
const BLOCK_COLOR = 0x00_01;
const KIND_TO_CODE: Record.ReadonlyRecord<SwatchKind, number> = { global: 0, spot: 1, process: 2 };
const CODE_TO_KIND: ReadonlyMap<number, SwatchKind> = new Map([
    [0, 'global'],
    [1, 'spot'],
    [2, 'process'],
]);

const F32_BE = getF32Codec({ endian: Endian.Big });
const Utf16BeZCodec = Utf16Be.prefixedZCodec(Utf16Be.u16);
const ColorPrefixCodec = getStructCodec([
    ['name', Utf16BeZCodec],
    ['model', fixCodecSize(getUtf8Codec(), 4)],
]);
const Float1Codec = getTupleCodec([F32_BE]);
const Float3Codec = getTupleCodec([F32_BE, F32_BE, F32_BE]);
const Float4Codec = getTupleCodec([F32_BE, F32_BE, F32_BE, F32_BE]);
const FileCodec = getHiddenPrefixCodec(
    getStructCodec([
        ['major', Utf16Be.u16],
        ['minor', Utf16Be.u16],
        [
            'blocks',
            getArrayCodec(
                getStructCodec([
                    ['type', Utf16Be.u16],
                    ['body', addCodecSizePrefix(getBytesCodec(), Utf16Be.u32)],
                ]),
                { size: Utf16Be.u32, requireSizePrefix: true },
            ),
        ],
    ]),
    [getConstantCodec(getUtf8Codec().encode('ASEF'))],
);
const EMPTY_STATE: DecodeState = { swatches: [], groups: [], currentGroup: Option.none() };

// --- [MODELS] --------------------------------------------------------------------------

const ModelTag = Schema.Literals<readonly ModelKey[]>(['RGB ', 'LAB ', 'CMYK', 'GRAY']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const codecFail = (detail: string, subject: string) => ColorError.of({ _tag: 'Codec', format: 'ase', detail }, subject);
const tryRead = <A>(read: () => A, detail: string, subject: string): Result.Result<A, ColorError> => Result.try({ try: read, catch: codecFail(detail, subject) });

const encodeColorModel = (color: Color) => {
    const srgb = color.space === 'lab' ? color : color.to('srgb');
    return color.space === 'lab' ? (['LAB ', Float3Codec.encode([(color.coords[0] ?? 0) / 100, color.coords[1] ?? 0, color.coords[2] ?? 0])] as const) : (['RGB ', Float3Codec.encode([srgb.coords[0] ?? 0, srgb.coords[1] ?? 0, srgb.coords[2] ?? 0])] as const);
};

const encodeSwatchBlock = (swatch: Swatch) => {
    const [model, values] = Palette.Value.match(swatch.value, {
        Color: ({ color }) => encodeColorModel(color),
        Cmyk: ({ c, m, y, k }) => ['CMYK', Float4Codec.encode([c, m, y, k])] as const,
        Gray: ({ gray }) => ['GRAY', Float1Codec.encode([gray])] as const,
    });
    return {
        type: BLOCK_COLOR,
        body: Bytes.concat([new Uint8Array(ColorPrefixCodec.encode({ name: swatch.name, model })), new Uint8Array(values), new Uint8Array(Utf16Be.u16.encode(KIND_TO_CODE[swatch.kind]))]),
    };
};

const encode = (palette: Palette): Result.Result<Uint8Array, ColorError> =>
    tryRead(
        () => {
            const blocks = [...palette.swatches.map(encodeSwatchBlock), ...palette.groups.flatMap((group) => [{ type: BLOCK_GROUP_START, body: new Uint8Array(Utf16BeZCodec.encode(group.name)) }, ...group.swatches.map(encodeSwatchBlock), { type: BLOCK_GROUP_END, body: new Uint8Array(0) }])];
            return new Uint8Array(FileCodec.encode({ major: 1, minor: 0, blocks }));
        },
        'failed to encode ASE binary',
        'ase',
    );

const readChannels = (modelKey: ModelKey, body: ReadonlyUint8Array, offset: number): readonly [readonly number[], number] =>
    Match.value(modelKey).pipe(
        Match.when('CMYK', () => Float4Codec.read(body, offset)),
        Match.when('GRAY', () => Float1Codec.read(body, offset)),
        Match.orElse(() => Float3Codec.read(body, offset)),
    );

const toSwatchValue = (modelKey: ModelKey, channels: readonly number[]): SwatchValue =>
    Match.value(modelKey).pipe(
        Match.when('RGB ', () => ({ _tag: 'Color' as const, color: Color.of('srgb', [channels[0] ?? 0, channels[1] ?? 0, channels[2] ?? 0]) })),
        Match.when('LAB ', () => ({ _tag: 'Color' as const, color: Color.of('lab', [(channels[0] ?? 0) * 100, channels[1] ?? 0, channels[2] ?? 0]) })),
        Match.when('CMYK', () => ({ _tag: 'Cmyk' as const, c: Color.clampUnit(channels[0] ?? 0), m: Color.clampUnit(channels[1] ?? 0), y: Color.clampUnit(channels[2] ?? 0), k: Color.clampUnit(channels[3] ?? 0) })),
        Match.when('GRAY', () => ({ _tag: 'Gray' as const, gray: Color.clampUnit(channels[0] ?? 0) })),
        Match.exhaustive,
    );

const decodeColorBody = (body: ReadonlyUint8Array, subject: string): Result.Result<Swatch, ColorError> =>
    Result.gen(function* () {
        const [{ name, model }, valuesOffset] = yield* tryRead(() => ColorPrefixCodec.read(body, 0), 'truncated ASE color block prefix', subject);
        const modelKey = yield* Result.fromOption(Schema.decodeUnknownOption(ModelTag)(model), codecFail(`unsupported ASE color model ${model}`, subject));
        const [channels, end] = yield* tryRead(() => readChannels(modelKey, body, valuesOffset), `truncated ASE ${model.trim()} channels`, subject);
        yield* Result.liftPredicate(channels, (items) => items.every(Number.Number.isFinite), codecFail(`non-finite ${model.trim()} components`, subject));
        const [kindCode, finalOffset] = yield* tryRead(() => Utf16Be.u16.read(body, end), 'missing ASE swatch kind', subject);
        yield* Result.liftPredicate(finalOffset, (offset) => offset === body.byteLength, codecFail('unexpected ASE color block length', subject));
        const kind = yield* Result.fromOption(Option.fromUndefinedOr(CODE_TO_KIND.get(kindCode)), codecFail(`invalid ASE swatch kind ${kindCode}`, subject));
        return Palette.Swatch.make({ name, value: toSwatchValue(modelKey, channels), kind });
    });

const stepBlock = (state: DecodeState, block: AseBlock, subject: string): Result.Result<DecodeState, ColorError> =>
    Match.value(block.type).pipe(
        Match.when(BLOCK_GROUP_START, () =>
            Option.match(state.currentGroup, {
                onSome: () => Result.fail(codecFail('nested ASE groups are invalid', subject)()),
                onNone: () =>
                    Result.map(
                        tryRead(() => Utf16BeZCodec.decode(block.body), 'truncated UTF-16BE string', subject),
                        (name) => ({ ...state, currentGroup: Option.some({ name, swatches: [] }) }),
                    ),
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
        const file = yield* tryRead(() => FileCodec.decode(bytes), 'invalid or truncated ASE binary', subject);
        yield* Result.liftPredicate(file, ({ major, minor }) => major === 1 && minor === 0, codecFail(`unsupported ASE version ${file.major}.${file.minor}`, subject));
        const finalState = yield* file.blocks.reduce<Result.Result<DecodeState, ColorError>>((acc, block) => Result.flatMap(acc, (state) => stepBlock(state, block, subject)), Result.succeed(EMPTY_STATE));
        yield* Option.match(finalState.currentGroup, { onNone: () => Result.void, onSome: () => Result.fail(codecFail('unclosed ASE group at end of file', subject)()) });
        return Palette.make({ groups: finalState.groups, swatches: finalState.swatches });
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ase = { encode, decode } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ase };
