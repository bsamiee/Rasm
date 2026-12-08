import { Endian, type FixedSizeCodec, type ReadonlyUint8Array, addCodecSizePrefix, fixCodecSize, getArrayCodec, getBytesCodec, getConstantCodec, getF32Codec, getHiddenPrefixCodec, getI16Codec, getStructCodec, getTupleCodec, getU16Codec, getU32Codec, getUtf8Codec, transformCodec } from '@solana/codecs';
import { spaces } from 'colorjs.io/fn';
import { Array, Bytes, Effect, Formatter, Match, Number, Option, Predicate, Record, Result, Schema, SchemaGetter, String, Struct } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const U16 = getU16Codec({ endian: Endian.Big });
const I16 = getI16Codec({ endian: Endian.Big });
const U32 = getU32Codec({ endian: Endian.Big });
const F32 = getF32Codec({ endian: Endian.Big });
const UTF16 = new TextDecoder('utf-16be');

const text = (prefix: FixedSizeCodec<number>) =>
    transformCodec(
        addCodecSizePrefix(
            getBytesCodec(),
            transformCodec(
                prefix,
                (bytes: number) => bytes / 2,
                (units: number) => units * 2,
            ),
        ),
        (value: string) => getArrayCodec(U16, { size: 'remainder' }).encode([...Array.makeBy(value.length, (index) => value.charCodeAt(index)), 0]),
        (bytes: ReadonlyUint8Array) => UTF16.decode(bytes).replace(/\0$/u, ''),
    );

const ASE = {
    file: getHiddenPrefixCodec(
        getArrayCodec(
            getStructCodec([
                ['type', U16],
                ['body', addCodecSizePrefix(getBytesCodec(), U32)],
            ]),
            { size: U32, requireSizePrefix: true },
        ),
        [getConstantCodec(getUtf8Codec().encode('ASEF')), getConstantCodec(U16.encode(1)), getConstantCodec(U16.encode(0))],
    ),
    name: text(U16),
    head: getStructCodec([
        ['name', text(U16)],
        ['model', fixCodecSize(getUtf8Codec(), 4)],
    ]),
    channels: getArrayCodec(F32, { size: 'remainder' }),
    block: { color: 0x00_01, open: 0xc0_01, close: 0xc0_02 },
} as const;

const ENTRY = getStructCodec([
    ['space', U16],
    ['channels', getTupleCodec([U16, U16, U16, U16])],
]);

const ACO = {
    v1: getHiddenPrefixCodec(getArrayCodec(ENTRY, { size: U16, requireSizePrefix: true }), [getConstantCodec(U16.encode(1))]),
    v2: getHiddenPrefixCodec(
        getArrayCodec(
            getStructCodec([
                ['entry', ENTRY],
                ['name', text(U32)],
            ]),
            { size: U16, requireSizePrefix: true },
        ),
        [getConstantCodec(U16.encode(2))],
    ),
    signed: (value: number) => I16.decode(U16.encode(value)),
    unsigned: (value: number) => U16.decode(I16.encode(Math.round(Number.clamp(value, { minimum: -32_768, maximum: 32_767 })))),
    scaled: (value: number, maximum: number) => Math.round(Number.clamp(value * maximum, { minimum: 0, maximum })),
} as const;

const DTCG = Record.fromIterableWith([spaces.sRGB, spaces.sRGB_Linear, spaces.HSL, spaces.HWB, spaces.Lab, spaces.LCH, spaces.OKLab, spaces.OKLCH, spaces.P3, spaces.A98RGB, spaces.ProPhoto, spaces.REC_2020, spaces.XYZ_D65, spaces.XYZ_D50], (space) => [space.cssId, space] as const);

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const Kind = Schema.Literals(['global', 'spot', 'process']);
const Value = Schema.TaggedUnion({
    Color: { color: Color },
    Cmyk: { c: Unit, m: Unit, y: Unit, k: Unit },
    Gray: { gray: Unit },
});

class Swatch extends Schema.Opaque<Swatch>()(Schema.Struct({ name: Schema.String, value: Value, kind: Kind.pipe(Schema.withConstructorDefault(Effect.succeed(Kind.literals[2]))) })) {}

class Group extends Schema.Opaque<Group>()(Schema.Struct({ name: Schema.String, swatches: Schema.Array(Swatch) })) {}

const Component = Schema.Union([Schema.Finite, Schema.Literal('none')]).pipe(
    Schema.decodeTo(Schema.NullOr(Schema.Finite), {
        decode: SchemaGetter.transform((value) => (value === 'none' ? null : value)),
        encode: SchemaGetter.transform((value) => value ?? 'none'),
    }),
);

const Token = Schema.Struct({
    $value: Schema.Struct({ colorSpace: Schema.String, components: Schema.Tuple([Component, Component, Component]), alpha: Schema.optionalKey(Unit) }),
    $extensions: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
});

const Extension = Schema.Struct({ kind: Schema.optionalKey(Kind), device: Schema.optionalKey(Schema.Union([Value.cases.Cmyk, Value.cases.Gray])) });

const Document = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown));

class Palette extends Schema.Class<Palette, { readonly brand: unique symbol }>('Palette')({
    name: Schema.optionalKey(Schema.String),
    groups: Schema.Array(Group).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    swatches: Schema.Array(Swatch).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
}) {
    // --- [SCHEMAS]

    static readonly Swatch = Swatch;
    static readonly Group = Group;

    // --- [DECODERS]

    static readonly fromAse = (bytes: Uint8Array) => {
        const fail = ColorError.of({ _tag: 'Codec' }, 'ase');
        return Result.gen(function* () {
            const blocks = yield* Result.try({ try: () => ASE.file.decode(bytes), catch: fail });
            const events = yield* Result.all(
                blocks.map(({ type, body }) =>
                    Match.value(type).pipe(
                        Match.when(ASE.block.open, () => Result.try({ try: () => ASE.name.decode(body), catch: fail })),
                        Match.when(ASE.block.close, () => Result.succeed(undefined)),
                        Match.when(ASE.block.color, () =>
                            Result.gen(function* () {
                                const [{ name, model }, start] = yield* Result.try({ try: () => ASE.head.read(body, 0), catch: fail });
                                const { count, value } = yield* Result.fromOption(Record.get(ASE_MODELS, model), fail);
                                const [channels, end] = yield* Result.try({ try: () => getArrayCodec(F32, { size: count }).read(body, start), catch: fail });
                                const [code, final] = yield* Result.try({ try: () => U16.read(body, end), catch: fail });
                                const kind = yield* Array.get(Kind.literals, code).pipe(
                                    Option.filter(() => final === body.byteLength && channels.every(Number.Number.isFinite)),
                                    Result.fromOption(fail),
                                );
                                return Swatch.make({ name, value: value(channels), kind });
                            }),
                        ),
                        Match.orElse(() => Result.fail(fail())),
                    ),
                ),
            );
            const nested = yield* events
                .reduce(
                    (state: Result.Result<{ readonly swatches: readonly Swatch[]; readonly groups: readonly Group[]; readonly open: Option.Option<Group> }, ColorError>, event) =>
                        Result.flatMap(state, ({ swatches, groups, open }) =>
                            Match.value(event).pipe(
                                Match.when(Predicate.isString, (name) => Option.match(open, { onNone: () => Result.succeed({ swatches, groups, open: Option.some(Group.make({ name, swatches: [] })) }), onSome: () => Result.fail(fail()) })),
                                Match.when(Predicate.isUndefined, () => Option.match(open, { onNone: () => Result.fail(fail()), onSome: (group) => Result.succeed({ swatches, groups: [...groups, group], open: Option.none<Group>() }) })),
                                Match.orElse((swatch) =>
                                    Option.match(open, {
                                        onNone: () => Result.succeed({ swatches: [...swatches, swatch], groups, open }),
                                        onSome: (group) => Result.succeed({ swatches, groups, open: Option.some(Group.make({ name: group.name, swatches: [...group.swatches, swatch] })) }),
                                    }),
                                ),
                            ),
                        ),
                    Result.succeed({ swatches: [], groups: [], open: Option.none() }),
                )
                .pipe(Result.filterOrFail(({ open }) => Option.isNone(open), fail));
            return Palette.make({ groups: nested.groups, swatches: nested.swatches });
        });
    };

    static readonly fromAco = (bytes: Uint8Array) => {
        const fail = ColorError.of({ _tag: 'Codec' }, 'aco');
        return Result.gen(function* () {
            const named = yield* Result.orElse(Result.try({ try: () => ACO.v2.decode(bytes), catch: fail }), () =>
                Result.try({
                    try: () => {
                        const [entries, offset] = ACO.v1.read(bytes, 0);
                        return offset < bytes.byteLength ? ACO.v2.read(bytes, offset)[0] : entries.map((entry) => ({ entry, name: '' }));
                    },
                    catch: fail,
                }),
            );
            const swatches = yield* Result.all(
                named.map(({ entry: { space, channels }, name }) =>
                    Option.fromUndefinedOr(ACO_SPACES.get(space)).pipe(
                        Result.fromOption(fail),
                        Result.map((decode) => Swatch.make({ name, value: decode(channels) })),
                    ),
                ),
            );
            return Palette.make({ swatches });
        });
    };

    static readonly fromDtcg = (json: string, extensionKey?: string) => {
        const token = (name: string, value: unknown, type: string | undefined) => {
            const fail = ColorError.of({ _tag: 'Codec' }, name);
            return Match.value({ record: Predicate.isReadonlyObject(value), type }).pipe(
                Match.when({ record: true, type: 'color' }, () =>
                    Result.gen(function* () {
                        const { $value, $extensions } = yield* Result.mapError(Schema.decodeUnknownResult(Token)(value), fail);
                        const space = yield* Result.fromOption(Record.get(DTCG, $value.colorSpace), fail);
                        const extension = yield* Result.mapError(Schema.decodeUnknownResult(Schema.UndefinedOr(Extension))(extensionKey === undefined ? undefined : $extensions?.[extensionKey]), fail);
                        return Option.some(Swatch.make({ name, value: extension?.device ?? { _tag: 'Color', color: Color.of(space, $value.components, $value.alpha ?? 1) }, ...(extension?.kind === undefined ? {} : { kind: extension.kind }) }));
                    }),
                ),
                Match.when({ record: true, type: Predicate.isString }, () => Result.succeed(Option.none<Swatch>())),
                Match.orElse(() => Result.fail(fail())),
            );
        };
        return Result.gen(function* () {
            const document = yield* Result.mapError(Schema.decodeResult(Document)(json), ColorError.of({ _tag: 'Codec' }, 'dtcg'));
            const type = typed(document, undefined);
            const [groups, tokens] = Array.partition(
                Record.toEntries(document).filter(([key]) => !key.startsWith('$')),
                ([name, value]) => (Predicate.isReadonlyObject(value) && !Record.has(value, '$value') ? Result.succeed({ name, node: value, type: typed(value, type) }) : Result.fail({ name, value })),
            );
            const swatches = yield* Result.all(tokens.map(({ name, value }) => token(name, value, typed(value, type))));
            const decoded = yield* Result.all(groups.map((group) => Result.map(Result.all(leaves('', group.node, group.type).map((leaf) => token(leaf.name, leaf.value, leaf.type))), (found) => ({ ...group, swatches: Array.getSomes(found) }))));
            return Palette.make({
                ...(Predicate.isString(document['$description']) ? { name: document['$description'] } : {}),
                swatches: Array.getSomes(swatches),
                groups: decoded.filter((group) => group.type === undefined || group.type === 'color' || Array.isArrayNonEmpty(group.swatches)).map((group) => Group.make({ name: group.name, swatches: group.swatches })),
            });
        });
    };

    // --- [QUERIES]

    get allSwatches(): readonly Swatch[] {
        return [...this.swatches, ...this.groups.flatMap((group) => group.swatches)];
    }

    // --- [ENCODERS]

    toAse() {
        return Result.try({
            try: () => new Uint8Array(ASE.file.encode([...this.swatches.map(colorEntry), ...this.groups.flatMap((group) => [{ type: ASE.block.open, body: ASE.name.encode(group.name) }, ...group.swatches.map(colorEntry), { type: ASE.block.close, body: new Uint8Array(0) }])])),
            catch: ColorError.of({ _tag: 'Codec' }, this.name ?? 'ase'),
        });
    }

    toAco(version: 1 | 2 = 2) {
        const swatches = this.allSwatches;
        const entries = swatches.map(({ value }) =>
            Value.match(value, {
                Color: ({ color }) => {
                    const [first, second, third] = (color.space === spaces.Lab ? color : color.to(spaces.sRGB)).coords;
                    return color.space === spaces.Lab
                        ? { space: 7, channels: [ACO.scaled((first ?? 0) / 100, 10_000), ACO.unsigned((second ?? 0) * 100), ACO.unsigned((third ?? 0) * 100), 0] as const }
                        : { space: 0, channels: [ACO.scaled(first ?? 0, 65_535), ACO.scaled(second ?? 0, 65_535), ACO.scaled(third ?? 0, 65_535), 0] as const };
                },
                Cmyk: ({ c, m, y, k }) => ({ space: 2, channels: [ACO.scaled(1 - c, 65_535), ACO.scaled(1 - m, 65_535), ACO.scaled(1 - y, 65_535), ACO.scaled(1 - k, 65_535)] as const }),
                Gray: ({ gray }) => ({ space: 8, channels: [ACO.scaled(gray, 10_000), 0, 0, 0] as const }),
            }),
        );
        return Result.try({
            try: () => Bytes.concat([new Uint8Array(ACO.v1.encode(entries)), ...(version === 1 ? [] : [new Uint8Array(ACO.v2.encode(entries.map((entry, index) => ({ entry, name: swatches[index]?.name ?? '' }))))])]),
            catch: ColorError.of({ _tag: 'Codec' }, this.name ?? 'aco'),
        });
    }

    toDtcg({ space = 2, extensionKey }: { readonly space?: number; readonly extensionKey?: string } = {}) {
        const tokens = (swatches: readonly Swatch[]) =>
            Record.fromIterableWith(swatches, ({ name, value, kind }) => {
                const { color, device } = Value.match(value, {
                    Color: (entry) => ({ color: entry.color, device: {} }),
                    Cmyk: (entry) => ({ color: Color.of(spaces.sRGB, [(1 - entry.c) * (1 - entry.k), (1 - entry.m) * (1 - entry.k), (1 - entry.y) * (1 - entry.k)]), device: { device: entry } }),
                    Gray: (entry) => ({ color: Color.of(spaces.sRGB, [entry.gray, entry.gray, entry.gray]), device: { device: entry } }),
                });
                const exported = Record.has(DTCG, color.space.cssId) ? color : color.to(spaces.sRGB);
                const extension = { ...(kind === Kind.literals[2] ? {} : { kind }), ...device };
                return [
                    name,
                    {
                        $type: 'color',
                        $value: { colorSpace: exported.space.cssId, components: exported.coords.map((coord) => coord ?? 'none'), ...(exported.alpha === null || exported.alpha === 1 ? {} : { alpha: exported.alpha }), hex: exported.toHex({ collapse: false, alpha: false }) },
                        ...(extensionKey === undefined || Struct.keys(extension).length === 0 ? {} : { $extensions: { [extensionKey]: extension } }),
                    },
                ] as const;
            });
        return Result.liftPredicate(
            { ...(this.name === undefined ? {} : { $description: this.name }), ...tokens(this.swatches), ...Record.fromIterableWith(this.groups, (group) => [group.name, { $type: 'color', ...tokens(group.swatches) }] as const) },
            () => [[...this.swatches, ...this.groups].map(({ name }) => name), ...this.groups.map((group) => group.swatches.map(({ name }) => name))].every((names) => names.every((name) => String.isNonEmpty(name) && !name.startsWith('$')) && new Set(names).size === names.length),
            () => ColorError.of({ _tag: 'Codec' }, this.name ?? 'dtcg')(),
        ).pipe(Result.map((document) => Formatter.formatJson(document, { space })));
    }
}

// --- [FORMATS] -------------------------------------------------------------------------

const ASE_MODELS = Record.fromEntries([
    ['RGB ', { count: 3, value: ([r = 0, g = 0, b = 0]: readonly number[]): Swatch['value'] => ({ _tag: 'Color', color: Color.of(spaces.sRGB, [r, g, b]) }) }],
    ['LAB ', { count: 3, value: ([l = 0, a = 0, b = 0]: readonly number[]): Swatch['value'] => ({ _tag: 'Color', color: Color.of(spaces.Lab, [l * 100, a, b]) }) }],
    ['CMYK', { count: 4, value: ([c = 0, m = 0, y = 0, k = 0]: readonly number[]): Swatch['value'] => ({ _tag: 'Cmyk', c: Color.clampUnit(c), m: Color.clampUnit(m), y: Color.clampUnit(y), k: Color.clampUnit(k) }) }],
    ['GRAY', { count: 1, value: ([gray = 0]: readonly number[]): Swatch['value'] => ({ _tag: 'Gray', gray: Color.clampUnit(gray) }) }],
] as const);

const ACO_SPACES = new Map<number, (channels: readonly [number, number, number, number]) => Swatch['value']>([
    [0, ([r, g, b]) => ({ _tag: 'Color', color: Color.of(spaces.sRGB, [r / 65_535, g / 65_535, b / 65_535]) })],
    [1, ([h, s, v]) => ({ _tag: 'Color', color: Color.of(spaces.HSV, [(h / 65_535) * 360, (s / 65_535) * 100, (v / 65_535) * 100]) })],
    [2, ([c, m, y, k]) => ({ _tag: 'Cmyk', c: Color.clampUnit(1 - c / 65_535), m: Color.clampUnit(1 - m / 65_535), y: Color.clampUnit(1 - y / 65_535), k: Color.clampUnit(1 - k / 65_535) })],
    [7, ([l, a, b]) => ({ _tag: 'Color', color: Color.of(spaces.Lab, [l / 100, ACO.signed(a) / 100, ACO.signed(b) / 100]) })],
    [8, ([gray]) => ({ _tag: 'Gray', gray: Color.clampUnit(gray / 10_000) })],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const colorEntry = ({ name, value, kind }: Swatch) => {
    const { model, channels } = Value.match(value, {
        Color: ({ color }) => (color.space === spaces.Lab ? { model: 'LAB ', channels: [(color.coords[0] ?? 0) / 100, color.coords[1] ?? 0, color.coords[2] ?? 0] } : { model: 'RGB ', channels: color.to(spaces.sRGB).coords.map((channel) => channel ?? 0) }),
        Cmyk: ({ c, m, y, k }) => ({ model: 'CMYK', channels: [c, m, y, k] }),
        Gray: ({ gray }) => ({ model: 'GRAY', channels: [gray] }),
    });
    return { type: ASE.block.color, body: Bytes.concat([new Uint8Array(ASE.head.encode({ name, model })), new Uint8Array(ASE.channels.encode(channels)), new Uint8Array(U16.encode(Kind.literals.indexOf(kind)))]) };
};

const typed = (value: unknown, inherited: string | undefined) => (Predicate.isReadonlyObject(value) && Predicate.isString(value['$type']) ? value['$type'] : inherited);

const leaves = (prefix: string, node: Record.ReadonlyRecord<string, unknown>, type: string | undefined): readonly { readonly name: string; readonly value: unknown; readonly type: string | undefined }[] =>
    Record.toEntries(node)
        .filter(([key]) => key === '$root' || !key.startsWith('$'))
        .flatMap(([key, value]) => {
            const name = key === '$root' && String.isNonEmpty(prefix) ? prefix : [prefix, key].filter(String.isNonEmpty).join('.');
            return Predicate.isReadonlyObject(value) && !Record.has(value, '$value') ? leaves(name, value, typed(value, type)) : [{ name, value, type: typed(value, type) }];
        });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Palette };
