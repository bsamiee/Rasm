import {
    Endian,
    type FixedSizeCodec,
    type ReadonlyUint8Array,
    addCodecSizePrefix,
    combineCodec,
    createDecoderThatConsumesEntireByteArray,
    createDependentStructDecoder,
    fixCodecSize,
    getArrayCodec,
    getArrayDecoder,
    getArrayEncoder,
    getBytesCodec,
    getConstantCodec,
    getF32Codec,
    getHiddenPrefixCodec,
    getI16Codec,
    getLiteralUnionCodec,
    getStructCodec,
    getStructEncoder,
    getTupleCodec,
    getU16Codec,
    getU32Codec,
    getUtf8Codec,
    transformCodec,
    transformDecoder,
    transformEncoder,
} from '@solana/codecs';
import { deltaEOK } from '@texel/color';
import { type ColorSpace, type RGBColorSpace, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array, Bytes, Effect, Formatter, Match, Number, Option, Order, Predicate, Record, Result, Schema, SchemaGetter, String, Struct, pipe } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Leaf = { readonly name: string; readonly value: unknown; readonly type: string | undefined };

// --- [CONSTANTS] -----------------------------------------------------------------------

const U16 = getU16Codec({ endian: Endian.Big });
const I16 = getI16Codec({ endian: Endian.Big });
const U32 = getU32Codec({ endian: Endian.Big });
const F32 = getF32Codec({ endian: Endian.Big });
const UTF16 = new TextDecoder('utf-16be');
const DEGREES = new Intl.NumberFormat(undefined, { style: 'unit', unit: 'degree', unitDisplay: 'narrow', signDisplay: 'exceptZero' });
const TURN = 360;
const U16_MAX = 2 ** 16 - 1;

const ENTRY = getStructCodec([
    ['space', U16],
    ['channels', getTupleCodec([U16, U16, U16, U16])],
]);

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

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const Kind = Schema.Literals(['global', 'spot', 'process']);
const Value = Schema.TaggedUnion({
    Color: { color: Color },
    Cmyk: { c: Unit, m: Unit, y: Unit, k: Unit },
    Gray: { gray: Unit },
});
const Spread = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: TURN / 2, exclusiveMinimum: true, exclusiveMaximum: true }));
const Harmony = Schema.TaggedUnion({
    Complementary: {},
    Triadic: {},
    Analogous: { angle: Spread },
    Split: { angle: Spread },
});

class Swatch extends Schema.Opaque<Swatch>()(Schema.Struct({ name: Schema.String, value: Value, kind: Kind.pipe(Schema.withConstructorDefault(Effect.succeed<typeof Kind.Type>('process'))) })) {}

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

const Reference = Schema.TemplateLiteralParser(['{', Schema.String, '}']);

class Palette extends Schema.Class<Palette, { readonly brand: unique symbol }>('Palette')({
    name: Schema.optionalKey(Schema.String),
    groups: Schema.Array(Group).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    swatches: Schema.Array(Swatch).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
}) {
    // --- [SCHEMAS]

    static readonly Swatch = Swatch;
    static readonly Group = Group;
    static readonly Harmony = Harmony;

    // --- [CONSTRUCTORS]

    static readonly harmony = (seed: Color, rule: typeof Harmony.Type): Palette => {
        const [lightness, chroma, hue] = seed.to(spaces.OKLCH).coords;
        const gamut = Array.findFirst(Record.values(Color.gamuts), ({ space }) => seed.inGamut(space));
        return Palette.make({
            name: rule._tag,
            swatches: Harmony.match(rule, {
                Complementary: () => regular(2),
                Triadic: () => regular(3),
                Analogous: ({ angle }) => [-angle, 0, angle],
                Split: ({ angle }) => [0, TURN / 2 - angle, TURN / 2 + angle],
            }).map((rotation) => {
                const turned = hue === null ? null : constrain(hue + rotation);
                const bounded = Option.match(gamut, { onNone: () => chroma, onSome: ({ oklch }) => Math.min(chroma ?? 0, oklch.maxChroma([lightness ?? 0, 0, turned ?? 0])) });
                return Swatch.make({ name: DEGREES.format(rotation), value: { _tag: 'Color', color: Color.of(spaces.OKLCH, [lightness, bounded, turned], seed.alpha).to(seed.space) } });
            }),
        });
    };

    static readonly fromPixels = (pixels: Uint8Array | Uint8ClampedArray | Uint16Array, { channels, count, space = spaces.sRGB }: { readonly channels: 3 | 4; readonly count: number; readonly space?: RGBColorSpace }) =>
        Result.gen(function* () {
            yield* Result.liftPredicate(
                pixels.length % channels,
                (partial) => partial === 0,
                () => ColorError.of({ _tag: 'Codec' }, 'pixels')(),
            );
            const levels = 2 ** (8 * pixels.BYTES_PER_ELEMENT);
            const maximum = levels - 1;
            const points = pixels
                .keys()
                .reduce((held, index) => {
                    const key = ((pixels[index] ?? 0) * levels + (pixels[index + 1] ?? 0)) * levels + (pixels[index + 2] ?? 0);
                    return index % channels === 0 ? held.set(key, (held.get(key) ?? 0) + (channels === 4 ? (pixels[index + 3] ?? 0) / maximum : 1)) : held;
                }, new Map<number, number>())
                .entries()
                .filter(([, weight]) => weight > 0)
                .map(([key, weight]) => ({ weight, lab: space.to(spaces.OKLab, [Math.floor(key / levels ** 2) / maximum, (Math.floor(key / levels) % levels) / maximum, (key % levels) / maximum]).map((coord) => coord ?? 0) }))
                .toArray();
            const present = yield* Array.match(points, { onEmpty: () => Result.fail(ColorError.of({ _tag: 'Range', expected: 1, received: 0 }, 'pixels')()), onNonEmpty: Result.succeed });
            const heaviest = Array.max(
                present,
                Order.mapInput(Number.Order, ({ weight }) => weight),
            );
            const seeded = (chosen: Array.NonEmptyReadonlyArray<number[]>, scored: Array.NonEmptyReadonlyArray<(typeof present)[number] & { readonly nearest: number }>): Array.NonEmptyReadonlyArray<number[]> => {
                const farthest = Array.max(
                    scored,
                    Order.mapInput(Number.Order, ({ weight, nearest }) => weight * nearest ** 2),
                );
                return chosen.length >= count || farthest.nearest === 0
                    ? chosen
                    : seeded(
                          Array.append(chosen, farthest.lab),
                          Array.map(scored, (point) => ({ ...point, nearest: Math.min(point.nearest, deltaEOK(point.lab, farthest.lab)) })),
                      );
            };
            const step = (centroids: Array.NonEmptyReadonlyArray<number[]>) => {
                const assigned = present.map((point) => {
                    const distances = Array.map(centroids, (centroid) => deltaEOK(point.lab, centroid));
                    const distance = Array.min(distances, Number.Order);
                    return { point, distance, index: distances.indexOf(distance) };
                });
                const members = Map.groupBy(assigned, ({ index }) => index);
                return {
                    clusters: Array.map(centroids, (centroid, index) => {
                        const held = members.get(index) ?? [];
                        const weight = Number.sumAll(held.map(({ point }) => point.weight));
                        return { weight, lab: weight > 0 ? centroid.map((_, axis) => Number.sumAll(held.map(({ point }) => point.weight * (point.lab[axis] ?? 0))) / weight) : centroid };
                    }),
                    cost: Number.sumAll(assigned.map(({ point, distance }) => point.weight * distance ** 2)),
                };
            };
            const converged = (current: ReturnType<typeof step>): ReturnType<typeof step> => {
                const next = step(Array.map(current.clusters, ({ lab }) => lab));
                return next.cost < current.cost ? converged(next) : current;
            };
            const ordered = pipe(
                Array.map(present, (point) => ({ ...point, nearest: deltaEOK(point.lab, heaviest.lab) })),
                (scored) => seeded([heaviest.lab], scored),
                step,
                converged,
                Struct.get('clusters'),
                Array.sortWith(({ weight }) => weight, Order.flip(Number.Order)),
                Array.map(({ weight, lab: [l = 0, a = 0, b = 0] }) => ({ weight, color: Color.of(spaces.OKLab, [l, a, b]) })),
            );
            return {
                dominant: Array.headNonEmpty(ordered).color,
                palette: Palette.make({ swatches: ordered.filter(({ weight }) => weight > 0).map(({ color }) => Swatch.make({ name: color.toHex({ collapse: false }), value: { _tag: 'Color', color } })) }),
            };
        });

    // --- [DECODERS]

    static readonly fromAse = (bytes: Uint8Array) => {
        const fail = ColorError.of({ _tag: 'Codec' }, 'ase');
        return Result.gen(function* () {
            const blocks = yield* Result.try({ try: () => ASE.file.decode(bytes), catch: fail });
            const swatch = (body: ReadonlyUint8Array) => Result.try({ try: () => ASE_SWATCH.decode(body), catch: fail });
            const entries = yield* Result.all(
                Array.chop(blocks, (pending) => {
                    const { type, body } = Array.headNonEmpty(pending);
                    const rest = Array.tailNonEmpty(pending);
                    return Match.value(type).pipe(
                        Match.when(ASE.block.color, () => [Result.map(swatch(body), (found) => ({ swatches: [found], groups: Array.empty<Group>() })), rest] as const),
                        Match.when(ASE.block.open, () => {
                            const [members, [close, ...after]] = Array.span(rest, (block) => block.type === ASE.block.color);
                            return [
                                Result.gen(function* () {
                                    yield* Result.liftPredicate(close?.type, (closing) => closing === ASE.block.close, fail);
                                    return { swatches: Array.empty<Swatch>(), groups: [Group.make({ name: yield* Result.try({ try: () => ASE.group.decode(body), catch: fail }), swatches: yield* Result.all(members.map((member) => swatch(member.body))) })] };
                                }),
                                after,
                            ] as const;
                        }),
                        Match.orElse(() => [Result.fail(fail()), []] as const),
                    );
                }),
            );
            return Palette.make({ swatches: entries.flatMap(Struct.get('swatches')), groups: entries.flatMap(Struct.get('groups')) });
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
                    Array.findFirst(Record.values(ACO.spaces), ({ code }) => code === space).pipe(
                        Result.fromOption(fail),
                        Result.map((row) => Swatch.make({ name, value: row.decode(channels) })),
                    ),
                ),
            );
            return Palette.make({ swatches });
        });
    };

    static readonly fromDtcg = (json: string, extensionKey?: string) =>
        Result.gen(function* () {
            const document = yield* Result.mapError(Schema.decodeResult(Document)(json), ColorError.of({ _tag: 'Codec' }, 'dtcg'));
            const type = typed(document, undefined);
            const index = new Map(leaves('', document, type).map((leaf) => [leaf.name, leaf] as const));
            const resolved = (leaf: Leaf, seen: ReadonlySet<string>): Result.Result<Leaf, ColorError> =>
                Option.liftPredicate(leaf.value, Predicate.isReadonlyObject).pipe(
                    Option.flatMap((token) => Option.map(Schema.decodeUnknownOption(Reference)(token['$value']), ([, path]) => ({ token, path }))),
                    Option.match({
                        onNone: () => Result.succeed(leaf),
                        onSome: ({ token, path }) =>
                            Option.fromUndefinedOr(index.get(path)).pipe(
                                Option.filter(() => !seen.has(path)),
                                Result.fromOption(ColorError.of({ _tag: 'Codec' }, leaf.name)),
                                Result.flatMap((target) => resolved(target, seen.union(new Set([path])))),
                                Result.map((found) => ({ ...leaf, value: { ...token, $value: Predicate.isReadonlyObject(found.value) ? found.value['$value'] : undefined }, type: leaf.type ?? found.type })),
                            ),
                    }),
                );
            const token = (leaf: Leaf) =>
                Result.flatMap(resolved(leaf, new Set()), ({ name, value, type: concrete }) => {
                    const fail = ColorError.of({ _tag: 'Codec' }, name);
                    return Match.value({ record: Predicate.isReadonlyObject(value), type: concrete }).pipe(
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
                });
            const [groups, tokens] = Array.partition(
                Record.toEntries(document).filter(([key]) => !key.startsWith('$')),
                ([name, value]) => (Predicate.isReadonlyObject(value) && !Record.has(value, '$value') ? Result.succeed({ name, node: value, type: typed(value, type) }) : Result.fail({ name, value, type: typed(value, type) })),
            );
            const swatches = yield* Result.all(tokens.map(token));
            const decoded = yield* Result.all(groups.map((group) => Result.map(Result.all(leaves('', group.node, group.type).map(token)), (found) => ({ ...group, swatches: Array.getSomes(found) }))));
            return Palette.make({
                ...(Predicate.isString(document['$description']) ? { name: document['$description'] } : {}),
                swatches: Array.getSomes(swatches),
                groups: decoded.filter((group) => group.type === undefined || group.type === 'color' || Array.isArrayNonEmpty(group.swatches)).map((group) => Group.make({ name: group.name, swatches: group.swatches })),
            });
        });

    // --- [QUERIES]

    get allSwatches(): readonly Swatch[] {
        return [...this.swatches, ...this.groups.flatMap((group) => group.swatches)];
    }

    // --- [ENCODERS]

    toAse() {
        return Result.try({
            try: () =>
                new Uint8Array(
                    ASE.file.encode([
                        ...this.swatches.map((swatch) => ({ type: ASE.block.color, body: ASE_SWATCH.encode(swatch) })),
                        ...this.groups.flatMap((group) => [{ type: ASE.block.open, body: ASE.group.encode(group.name) }, ...group.swatches.map((swatch) => ({ type: ASE.block.color, body: ASE_SWATCH.encode(swatch) })), { type: ASE.block.close, body: new Uint8Array(0) }]),
                    ]),
                ),
            catch: ColorError.of({ _tag: 'Codec' }, this.name ?? 'ase'),
        });
    }

    toAco(version: 1 | 2 = 2) {
        const swatches = this.allSwatches;
        const entries = swatches.map(({ value }) =>
            Value.match(value, {
                Color: ({ color }) => {
                    const row = Option.getOrElse(
                        Array.findFirst([ACO.spaces.lab, ACO.spaces.hsb], ({ space }) => space === color.space),
                        () => ACO.spaces.rgb,
                    );
                    return { space: row.code, channels: row.encode(color) };
                },
                Cmyk: (cmyk) => ({ space: ACO.spaces.cmyk.code, channels: ACO.spaces.cmyk.encode(cmyk) }),
                Gray: (gray) => ({ space: ACO.spaces.gray.code, channels: ACO.spaces.gray.encode(gray) }),
            }),
        );
        return Result.try({
            try: () => Bytes.concat([new Uint8Array(ACO.v1.encode(entries)), ...(version === 1 ? [] : [new Uint8Array(ACO.v2.encode(entries.map((entry, index) => ({ entry, name: swatches[index]?.name ?? '' }))))])]),
            catch: ColorError.of({ _tag: 'Codec' }, this.name ?? 'aco'),
        });
    }

    toDtcg({ space, extensionKey }: { readonly space?: number; readonly extensionKey?: string } = {}) {
        const tokens = (swatches: readonly Swatch[]) =>
            Record.fromIterableWith(swatches, ({ name, value, kind }) => {
                const { color, device } = Value.match(value, {
                    Color: (entry) => ({ color: entry.color, device: {} }),
                    Cmyk: (entry) => ({ color: Color.of(spaces.sRGB, [(1 - entry.c) * (1 - entry.k), (1 - entry.m) * (1 - entry.k), (1 - entry.y) * (1 - entry.k)]), device: { device: entry } }),
                    Gray: (entry) => ({ color: Color.of(spaces.sRGB, [entry.gray, entry.gray, entry.gray]), device: { device: entry } }),
                });
                const exported = Record.has(DTCG, color.space.cssId) ? color : color.to(spaces.sRGB);
                return [
                    name,
                    {
                        $type: 'color',
                        $value: { colorSpace: exported.space.cssId, components: exported.coords.map((coord) => coord ?? 'none'), ...(exported.alpha === null || exported.alpha === 1 ? {} : { alpha: exported.alpha }), hex: exported.toHex({ collapse: false, alpha: false }) },
                        ...(extensionKey === undefined ? {} : { $extensions: { [extensionKey]: { kind, ...device } } }),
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
    group: text(U16),
    model: fixCodecSize(getUtf8Codec(), 4),
    kind: getLiteralUnionCodec(Kind.literals, { size: U16 }),
    block: { color: 0x00_01, open: 0xc0_01, close: 0xc0_02 },
    models: {
        rgb: {
            model: 'RGB ',
            arity: 3,
            decode: ([r = 0, g = 0, b = 0]) => Value.cases.Color.make({ color: Color.of(spaces.sRGB, [r, g, b]) }),
            encode: (color: Color) => color.toGamut({ space: spaces.sRGB }).coords.map((channel) => channel ?? 0),
        },
        lab: {
            model: 'LAB ',
            arity: 3,
            decode: ([l = 0, a = 0, b = 0]) => Value.cases.Color.make({ color: Color.of(spaces.Lab, [l * 100, a, b]) }),
            encode: ({ coords: [l, a, b] }: Color) => [(l ?? 0) / 100, a ?? 0, b ?? 0],
        },
        cmyk: {
            model: 'CMYK',
            arity: 4,
            decode: ([c = 0, m = 0, y = 0, k = 0]) => Value.cases.Cmyk.make({ c: Color.clampUnit(c), m: Color.clampUnit(m), y: Color.clampUnit(y), k: Color.clampUnit(k) }),
            encode: ({ c, m, y, k }: typeof Value.cases.Cmyk.Type) => [c, m, y, k],
        },
        gray: {
            model: 'GRAY',
            arity: 1,
            decode: ([gray = 0]) => Value.cases.Gray.make({ gray: Color.clampUnit(gray) }),
            encode: ({ gray }: typeof Value.cases.Gray.Type) => [gray],
        },
    } satisfies Record<string, { readonly model: string; readonly arity: number; readonly decode: (channels: readonly number[]) => typeof Value.Type; readonly encode: (value: never) => readonly number[] }>,
} as const;

const ASE_SWATCH = combineCodec(
    transformEncoder(
        getStructEncoder([
            ['name', ASE.group],
            ['model', ASE.model],
            ['channels', getArrayEncoder(F32, { size: 'remainder' })],
            ['kind', ASE.kind],
        ]),
        ({ name, value, kind }: Swatch) => ({
            name,
            kind,
            ...Value.match(value, {
                Color: ({ color }) => (color.space === spaces.Lab ? { model: ASE.models.lab.model, channels: ASE.models.lab.encode(color) } : { model: ASE.models.rgb.model, channels: ASE.models.rgb.encode(color) }),
                Cmyk: (cmyk) => ({ model: ASE.models.cmyk.model, channels: ASE.models.cmyk.encode(cmyk) }),
                Gray: (gray) => ({ model: ASE.models.gray.model, channels: ASE.models.gray.encode(gray) }),
            }),
        }),
    ),
    transformDecoder(
        createDecoderThatConsumesEntireByteArray(
            createDependentStructDecoder()
                .field('name', ASE.group)
                .field(
                    'model',
                    transformDecoder(ASE.model, (model) =>
                        Option.getOrThrowWith(
                            Array.findFirst(Record.values(ASE.models), (row) => row.model === model),
                            ColorError.of({ _tag: 'Codec' }, model),
                        ),
                    ),
                )
                .field('channels', ({ model }) => getArrayDecoder(F32, { size: model.arity }))
                .field('kind', ASE.kind)
                .build(),
        ),
        ({ name, model, channels, kind }) => Swatch.make({ name, kind, value: model.decode(channels) }),
    ),
);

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
    spaces: {
        rgb: {
            code: 0,
            space: spaces.sRGB,
            decode: ([r, g, b]) => Value.cases.Color.make({ color: Color.of(spaces.sRGB, [r / U16_MAX, g / U16_MAX, b / U16_MAX]) }),
            encode: (color: Color) => {
                const [r, g, b] = color.toGamut({ space: spaces.sRGB }).coords;
                return [Math.round((r ?? 0) * U16_MAX), Math.round((g ?? 0) * U16_MAX), Math.round((b ?? 0) * U16_MAX), 0];
            },
        },
        hsb: {
            code: 1,
            space: spaces.HSV,
            decode: ([h, s, v]) => Value.cases.Color.make({ color: Color.of(spaces.HSV, [(h / U16_MAX) * TURN, (s / U16_MAX) * 100, (v / U16_MAX) * 100]) }),
            encode: ({ coords: [h, s, v] }: Color) => [Math.round(((h ?? 0) / TURN) * U16_MAX), Math.round(((s ?? 0) / 100) * U16_MAX), Math.round(((v ?? 0) / 100) * U16_MAX), 0],
        },
        cmyk: {
            code: 2,
            decode: ([c, m, y, k]) => Value.cases.Cmyk.make({ c: 1 - c / U16_MAX, m: 1 - m / U16_MAX, y: 1 - y / U16_MAX, k: 1 - k / U16_MAX }),
            encode: ({ c, m, y, k }: typeof Value.cases.Cmyk.Type) => [Math.round((1 - c) * U16_MAX), Math.round((1 - m) * U16_MAX), Math.round((1 - y) * U16_MAX), Math.round((1 - k) * U16_MAX)],
        },
        lab: {
            code: 7,
            space: spaces.Lab,
            decode: ([l, a, b]) => Value.cases.Color.make({ color: Color.of(spaces.Lab, [l / 100, I16.decode(U16.encode(a)) / 100, I16.decode(U16.encode(b)) / 100]) }),
            encode: ({ coords: [l, a, b] }: Color) => [Math.round((l ?? 0) * 100), U16.decode(I16.encode(Math.round((a ?? 0) * 100))), U16.decode(I16.encode(Math.round((b ?? 0) * 100))), 0],
        },
        gray: {
            code: 8,
            decode: ([gray]) => Value.cases.Gray.make({ gray: Color.clampUnit(gray / 10_000) }),
            encode: ({ gray }: typeof Value.cases.Gray.Type) => [Math.round(gray * 10_000), 0, 0, 0],
        },
    } satisfies Record<string, { readonly code: number; readonly space?: ColorSpace; readonly decode: (channels: readonly [number, number, number, number]) => typeof Value.Type; readonly encode: (value: never) => readonly [number, number, number, number] }>,
} as const;

const DTCG = Record.fromIterableWith([spaces.sRGB, spaces.sRGB_Linear, spaces.HSL, spaces.HWB, spaces.Lab, spaces.LCH, spaces.OKLab, spaces.OKLCH, spaces.P3, spaces.A98RGB, spaces.ProPhoto, spaces.REC_2020, spaces.XYZ_D65, spaces.XYZ_D50], (space) => [space.cssId, space] as const);

// --- [OPERATIONS] ----------------------------------------------------------------------

const regular = (sides: number) => Array.makeBy(sides, (side) => (TURN * side) / sides);

const typed = (value: unknown, inherited: string | undefined) => (Predicate.isReadonlyObject(value) && Predicate.isString(value['$type']) ? value['$type'] : inherited);

const leaves = (prefix: string, node: Record.ReadonlyRecord<string, unknown>, type: string | undefined): readonly Leaf[] =>
    Record.toEntries(node)
        .filter(([key]) => key === '$root' || !key.startsWith('$'))
        .flatMap(([key, value]) => {
            const name = key === '$root' && String.isNonEmpty(prefix) ? prefix : [prefix, key].filter(String.isNonEmpty).join('.');
            return Predicate.isReadonlyObject(value) && !Record.has(value, '$value') ? leaves(name, value, typed(value, type)) : [{ name, value, type: typed(value, type) }];
        });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Palette };
