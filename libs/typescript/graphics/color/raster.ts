import { XYZ, gamutMapOKLCH } from '@texel/color';
import { apply } from 'color-space/lut';
import { type ColorSpace, type PlainColorObject, RGBColorSpace, spaces, to, toGamut } from 'colorjs.io/fn';
import { Array, Function, Match, Number, Option, Record, Result, Schema } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import type { Lut } from '#/lut';

// --- [TYPES] ---------------------------------------------------------------------------

type Permutation<U extends string, K extends U = U> = [U] extends [never] ? readonly [] : K extends K ? readonly [K, ...Permutation<Exclude<U, K>>] : never;

type Samples<A> = { new (length: number): A; from(source: ArrayLike<number>): A; readonly BYTES_PER_ELEMENT: number };

// --- [SAMPLES] -------------------------------------------------------------------------

const integer = <A>(array: Samples<A>) => {
    const scale = 2 ** (8 * array.BYTES_PER_ELEMENT) - 1;
    return { array, scale, quantize: (value: number) => Math.round(Number.clamp(value * scale, { minimum: 0, maximum: scale })) };
};

const float = <A>(array: Samples<A>) => ({ array, scale: 1, quantize: Function.identity<number> });

const SAMPLES = {
    Uint8Array: integer<Uint8Array>(Uint8Array),
    Uint8ClampedArray: integer<Uint8ClampedArray>(Uint8ClampedArray),
    Uint16Array: integer<Uint16Array>(Uint16Array),
    Float16Array: float<Float16Array>(Float16Array),
    Float32Array: float<Float32Array>(Float32Array),
};

const RGB_SPACES = Record.values(spaces).filter(Schema.is(Schema.instanceOf(RGBColorSpace)));

// --- [MODELS] --------------------------------------------------------------------------

const Rgb = Schema.Literals(['r', 'g', 'b']);
const Rgba = Schema.Literals([...Rgb.literals, 'a']);
const Pixels = Schema.Int.check(Schema.isGreaterThan(0));
const Opaque = Schema.TemplateLiteralParser([Rgb, Rgb, Rgb]).pipe(Schema.refine((order): order is Permutation<typeof Rgb.Type> => Array.dedupe(order).length === order.length, { expected: 'a permutation of r, g and b' }));
const Associated = Schema.TemplateLiteralParser([Rgba, Rgba, Rgba, Rgba]).pipe(Schema.refine((order): order is Permutation<typeof Rgba.Type> => Array.dedupe(order).length === order.length, { expected: 'a permutation of r, g, b and a' }));
const Channels = Schema.TaggedUnion({ Opaque: { order: Opaque }, Straight: { order: Associated }, Premultiplied: { order: Associated } });

class Raster extends Schema.Class<Raster, { readonly brand: unique symbol }>('Raster')(
    Schema.Struct({
        width: Pixels,
        height: Pixels,
        space: Color.fields.space,
        channels: Channels,
        data: Schema.Union(Record.values(SAMPLES).map(({ array }) => Schema.instanceOf(array))),
    }).check(Schema.makeFilter(({ width, height, channels: { order }, data }) => data.length === width * height * order.length || `${data.length} samples hold no ${width}x${height} ${order.join('')} raster`)),
) {
    // --- [SCHEMAS]

    static readonly Channels = Channels;

    // --- [CONSTRUCTORS]

    static readonly fromImageData = ({ width, height, data, colorSpace = spaces.sRGB.cssId }: { readonly width: number; readonly height: number; readonly data: Uint8ClampedArray | Float16Array; readonly colorSpace?: string }): Result.Result<Raster, ColorError> =>
        Result.fromOption(
            Array.findFirst(RGB_SPACES, (space) => space.cssId === colorSpace),
            ColorError.of({ _tag: 'Parse' }, colorSpace),
        ).pipe(Result.flatMap((space) => Result.try({ try: () => Raster.make({ width, height, space, channels: Channels.cases.Straight.make({ order: Rgba.literals }), data }), catch: ColorError.of({ _tag: 'Codec' }, 'ImageData') })));

    // --- [SAMPLES]

    static readonly scale = (data: Raster['data']): number => SAMPLES[data[Symbol.toStringTag]].scale;

    // --- [CONVERSIONS]

    toPlain(): readonly PlainColorObject[] {
        const scale = Raster.scale(this.data);
        const order: readonly (typeof Rgba.Type)[] = this.channels.order;
        const association = associationOf(this.channels);
        const readers: readonly ((pixel: number) => number)[] = Rgba.literals.map((channel) =>
            Option.match(
                Array.findFirstIndex(order, (held) => held === channel),
                { onNone: () => Function.constant(1), onSome: (index) => (pixel: number) => (this.data[pixel * order.length + index] ?? 0) / scale },
            ),
        );
        return Array.makeBy(this.width * this.height, (pixel) => {
            const [r = 0, g = 0, b = 0, alpha = 1] = readers.map((read) => read(pixel));
            const unassociated = (value: number) => Option.getOrElse(Number.divide(value, association(alpha)), () => 0);
            return { space: this.space, coords: [unassociated(r), unassociated(g), unassociated(b)], alpha };
        });
    }

    map(space: ColorSpace, transform: (plain: PlainColorObject) => PlainColorObject): Raster {
        const row = SAMPLES[this.data[Symbol.toStringTag]];
        const order: readonly (typeof Rgba.Type)[] = this.channels.order;
        const association = associationOf(this.channels);
        const writers: readonly ((plain: PlainColorObject) => number)[] = order.map((channel) =>
            Option.match(
                Array.findFirstIndex(Rgb.literals, (held) => held === channel),
                {
                    onNone:
                        () =>
                        ({ alpha }: PlainColorObject) =>
                            alpha ?? 1,
                    onSome:
                        (index) =>
                        ({ coords, alpha }: PlainColorObject) =>
                            (coords[index] ?? 0) * association(alpha ?? 1),
                },
            ),
        );
        return Raster.make({
            ...this,
            space,
            data: row.array.from(
                this.toPlain()
                    .map(transform)
                    .flatMap((plain) => writers.map((write) => row.quantize(write(plain)))),
            ),
        });
    }

    to(space: RGBColorSpace, mapping: Parameters<Color['toGamut']>[0] = {}): Raster {
        const mapped = Match.value(mapping).pipe(
            Match.when({ gamut: Match.defined }, ({ gamut, method }) => (plain: PlainColorObject) => {
                const [lightness, chroma, hue] = to(plain, spaces.OKLCH).coords;
                const [x = 0, y = 0, z = 0] = gamutMapOKLCH([lightness ?? 0, chroma ?? 0, hue ?? 0], gamut.boundary, XYZ, [0, 0, 0], method);
                return to(to({ space: spaces.XYZ_D65, coords: [x, y, z], alpha: plain.alpha }, gamut.space), space);
            }),
            Match.orElse(
                ({ space: bound = space, ...rest }) =>
                    (plain: PlainColorObject) =>
                        to(to(toGamut(plain, { ...rest, space: bound.gamutSpace }), bound), space),
            ),
        );
        return this.map(space, mapped);
    }

    apply(lut: Lut): Raster {
        return this.map(lut.output, (plain) => {
            const [r = 0, g = 0, b = 0] = apply(
                lut.lattice,
                to(plain, lut.input).coords.map((coord) => coord ?? 0),
            );
            return { space: lut.output, coords: [r, g, b], alpha: plain.alpha };
        });
    }

    // --- [LAYOUT]

    reorder(order: Raster['channels']['order']): Raster {
        const row = SAMPLES[this.data[Symbol.toStringTag]];
        const source: readonly (typeof Rgba.Type)[] = this.channels.order;
        const target: readonly (typeof Rgba.Type)[] = order;
        const positions = target.map((channel) => Array.findFirstIndex(source, (held) => held === channel));
        return Raster.make({
            ...this,
            channels: Schema.is(Associated)(order) ? Channels.matchOrElse(this.channels, { Premultiplied: () => Channels.cases.Premultiplied.make({ order }) }, () => Channels.cases.Straight.make({ order })) : Channels.cases.Opaque.make({ order }),
            data: row.array.from(
                Array.makeBy(this.width * this.height, (pixel) =>
                    positions.map((position) =>
                        Option.match(position, {
                            onNone: () => row.scale,
                            onSome: (index) => this.data[pixel * source.length + index] ?? 0,
                        }),
                    ),
                ).flat(),
            ),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const associationOf: (channels: Raster['channels']) => (alpha: number) => number = Channels.matchOrElse({ Premultiplied: () => Function.identity<number> }, () => () => 1);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Raster };
