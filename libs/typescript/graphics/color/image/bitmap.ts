import { ColorSpace, type PlainColorObject, RGBColorSpace, spaces } from 'colorjs.io/fn';
import { Array, Effect, Equal, Function, Option, Record, Result, Schema } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const SAMPLES = {
    Uint8Array: { TypedArray: Uint8Array, scale: 0xff, step: 1 / 0xff },
    Uint8ClampedArray: { TypedArray: Uint8ClampedArray, scale: 0xff, step: 1 / 0xff },
    Uint16Array: { TypedArray: Uint16Array, scale: 0xff_ff, step: 1 / 0xff_ff },
    Float16Array: { TypedArray: Float16Array, scale: 1, step: 2 ** -11 },
    Float32Array: { TypedArray: Float32Array, scale: 1, step: 2 ** -24 },
} as const;

const CANVAS = { srgb: spaces.sRGB, 'display-p3': spaces.P3 };

const PRIMARIES = [
    [1, 0, 0],
    [0, 1, 0],
    [0, 0, 1],
] as const satisfies readonly PlainColorObject['coords'][];

// --- [TYPES] ---------------------------------------------------------------------------

type Permutation<U extends string, K extends U = U> = [U] extends [never] ? readonly [] : K extends K ? readonly [K, ...Permutation<Exclude<U, K>>] : never;

type Coords = PlainColorObject['coords'];

const Rgb = Schema.Literals(['r', 'g', 'b']);
const Rgba = Schema.Literals([...Rgb.literals, 'a']);
const Pixels = Schema.Int.check(Schema.isGreaterThan(0));
const RgbOrder = Schema.TemplateLiteralParser([Rgb, Rgb, Rgb]).pipe(
    Schema.refine((order): order is Permutation<typeof Rgb.Type> => Array.dedupe(order).length === order.length, { expected: 'permutation of r, g and b' }),
    Schema.withConstructorDefault(Effect.succeed(Rgb.literals)),
);
const RgbaOrder = Schema.TemplateLiteralParser([Rgba, Rgba, Rgba, Rgba]).pipe(
    Schema.refine((order): order is Permutation<typeof Rgba.Type> => Array.dedupe(order).length === order.length, { expected: 'permutation of r, g, b and a' }),
    Schema.withConstructorDefault(Effect.succeed(Rgba.literals)),
);
const Channels = Schema.TaggedUnion({ Opaque: { order: RgbOrder }, Straight: { order: RgbaOrder }, Premultiplied: { order: RgbaOrder } });

const STRAIGHT = Channels.cases.Straight.make({});

class Bitmap extends Schema.Class<Bitmap, { readonly brand: unique symbol }>('Bitmap')(
    Schema.Struct({
        width: Pixels,
        height: Pixels,
        space: Color.fields.space,
        channels: Channels.pipe(Schema.withConstructorDefault(Effect.succeed(STRAIGHT))),
        data: Schema.Union(Record.values(SAMPLES).map(({ TypedArray }) => Schema.instanceOf<abstract new () => Uint8Array | Uint8ClampedArray | Uint16Array | Float16Array | Float32Array>(TypedArray))),
    }).check(Schema.makeFilter(({ width, height, channels: { order }, data }) => data.length === width * height * order.length || `${data.length} samples hold no ${width}x${height} ${order.join('')} raster`)),
) {
    static readonly Channels = Channels;

    static readonly fromImageData = ({ width, height, data, colorSpace = spaces.sRGB.cssId }: { readonly width: number; readonly height: number; readonly data: Uint8ClampedArray | Float16Array; readonly colorSpace?: string }): Result.Result<Bitmap, ColorError> =>
        Result.fromNullishOr(ColorSpace.findFormat({ id: colorSpace, type: 'function' })?.space, ColorError.from({ _tag: 'Parse' }, colorSpace)).pipe(Result.flatMap((space) => Result.try({ try: () => Bitmap.make({ width, height, space, data }), catch: ColorError.from({ _tag: 'Codec' }, 'ImageData') })));

    static readonly maxSample = (data: Bitmap['data']): number => SAMPLES[data[Symbol.toStringTag]].scale;

    toPlain(): readonly PlainColorObject[] {
        return Array.makeBy(this.width * this.height, pixelReader(this));
    }

    toImageData(colorSpace: keyof typeof CANVAS = PRIMARIES.every(([red, green, blue]) => CANVAS.srgb.inGamut(this.space.to(CANVAS.srgb, [red, green, blue]))) ? 'srgb' : 'display-p3') {
        const { width, height } = this;
        const space = CANVAS[colorSpace];
        const isExtended = Bitmap.maxSample(this.data) === 1;
        const convert = converter(this.space, space);
        const converted = isExtended ? this.map(space, ({ coords, alpha }) => ({ space, coords: convert(coords), alpha })) : this.to(space);
        const { data } = converted.arrange({ channels: STRAIGHT, samples: isExtended ? 'Float16Array' : 'Uint8ClampedArray' });
        return { width, height, data: isExtended ? new Float16Array(data) : new Uint8ClampedArray(data), colorSpace };
    }

    map(space: ColorSpace, transform: (plain: PlainColorObject) => PlainColorObject): Bitmap {
        const { width, height, channels } = this;
        const { TypedArray, scale } = SAMPLES[this.data[Symbol.toStringTag]];
        const slots = channels.order.map((channel) => Rgba.literals.indexOf(channel));
        const data = new TypedArray(this.data.length);
        const read = pixelReader(this);
        const store = storeAt(scale);
        const alphaFactor = alphaFactorBetween(STRAIGHT, channels);
        new Uint8Array(width * height).forEach((_, pixel) => {
            const { coords, alpha } = transform(read(pixel));
            const opacity = alpha ?? 0;
            const factor = alphaFactor(opacity);
            slots.forEach((slot, offset) => {
                data[pixel * slots.length + offset] = store(slot === Rgb.literals.length ? opacity : (coords[slot] ?? 0) * factor);
            });
        });
        return Bitmap.make({ ...this, space, data });
    }

    to(space: RGBColorSpace, mapping: Parameters<typeof Color.gamutMapping>[0] = {}): Bitmap {
        const { scale, step } = SAMPLES[this.data[Symbol.toStringTag]];
        const target = mapping.gamut === undefined ? (mapping.space ?? space) : Color.gamuts[mapping.gamut].space;
        const toTarget = converter(this.space, target);
        const toOutput = converter(target, space);
        const isWithin = gamutTest(target, step / 2);
        const mapGamut = Color.gamutMapping(mapping, target);
        return this.space === space && target === space && scale > 1
            ? this
            : this.map(space, (plain) => {
                  const coords = toTarget(plain.coords);
                  return { space, coords: toOutput(isWithin(coords) ? coords : mapGamut(plain).coords), alpha: plain.alpha };
              });
    }

    arrange({ channels = this.channels, samples = this.data[Symbol.toStringTag] }: { readonly channels?: Bitmap['channels'] | undefined; readonly samples?: keyof typeof SAMPLES | undefined }): Bitmap {
        const { TypedArray, scale } = SAMPLES[samples];
        const { data } = this;
        const sourceScale = SAMPLES[data[Symbol.toStringTag]].scale;
        const sourceOrder: readonly string[] = this.channels.order;
        const sourceSlots = channels.order.map((channel) => sourceOrder.indexOf(channel));
        const alpha = sourceOrder.indexOf('a');
        const alphaFactor = alphaFactorBetween(this.channels, channels);
        const store = storeAt(scale);
        const readSample = (pixel: number, slot: number) => (slot === -1 ? 1 : (data[pixel * sourceOrder.length + slot] ?? 0) / sourceScale);
        return Equal.equals(channels, this.channels) && samples === data[Symbol.toStringTag]
            ? this
            : Bitmap.make({
                  ...this,
                  channels,
                  data: new TypedArray(this.width * this.height * sourceSlots.length).map((_, index) => {
                      const pixel = Math.floor(index / sourceSlots.length);
                      const slot = sourceSlots[index % sourceSlots.length] ?? -1;
                      return store(readSample(pixel, slot) * (slot === alpha ? 1 : alphaFactor(readSample(pixel, alpha))));
                  }),
              });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SAMPLES]

const storeAt = (scale: number) => (scale === 1 ? Function.identity<number> : (value: number) => (value >= 1 ? scale : Math.round(Math.max(value, 0) * scale)));

const alphaFactorBetween = (from: Bitmap['channels'], into: Bitmap['channels']) => {
    const { Premultiplied: isPremultiplied } = Channels.guards;
    const power = Number(isPremultiplied(into)) - Number(isPremultiplied(from));
    return power === 0 ? Function.constant(1) : (alpha: number) => (alpha === 0 ? 0 : alpha ** power);
};

const pixelReader = ({ channels, data, space }: Bitmap) => {
    const { scale } = SAMPLES[data[Symbol.toStringTag]];
    const order: readonly string[] = channels.order;
    const [red = 0, green = 0, blue = 0, alpha = 0] = Rgba.literals.map((channel) => order.indexOf(channel));
    const alphaFactor = alphaFactorBetween(channels, STRAIGHT);
    return (pixel: number): PlainColorObject => {
        const base = pixel * order.length;
        const opacity = alpha === -1 ? 1 : (data[base + alpha] ?? 0) / scale;
        const factor = alphaFactor(opacity) / scale;
        return { space, coords: [(data[base + red] ?? 0) * factor, (data[base + green] ?? 0) * factor, (data[base + blue] ?? 0) * factor], alpha: opacity };
    };
};

// --- [CONVERSIONS]

const isRgb = (space: ColorSpace | null): space is RGBColorSpace => space instanceof RGBColorSpace;

const isLinear = (space: ColorSpace | null): space is RGBColorSpace => isRgb(space) && Record.has(space.M, 'toXYZ');

const transferOf = (space: ColorSpace) =>
    isLinear(space)
        ? Option.some({ linear: space, decode: Function.identity<Coords>, encode: Function.identity<Coords> })
        : Option.map(Option.all({ curve: Option.liftPredicate(space, isRgb), linear: Option.liftPredicate(space.base, isLinear) }), ({ curve, linear }) => ({ linear, decode: (coords: Coords): Coords => curve.toBase(coords), encode: (light: Coords): Coords => curve.fromBase(light) }));

const converter = (from: ColorSpace, into: ColorSpace) =>
    Option.match(from === into ? Option.none() : Option.all({ source: transferOf(from), target: transferOf(into) }), {
        onNone:
            () =>
            (coords: Coords): Coords =>
                from.to(into, coords),
        onSome: ({ source, target }) => {
            const [[rr = 0, rg = 0, rb = 0] = [], [gr = 0, gg = 0, gb = 0] = [], [br = 0, bg = 0, bb = 0] = []] = PRIMARIES.map(([red, green, blue]) => source.linear.to(target.linear, [red, green, blue]).map((coord) => coord ?? 0));
            return ([first, second, third]: Coords): Coords => {
                const [red, green, blue] = source.decode([first ?? 0, second ?? 0, third ?? 0]);
                const r = red ?? 0;
                const g = green ?? 0;
                const b = blue ?? 0;
                return target.encode([rr * r + gr * g + br * b, rg * r + gg * g + bg * b, rb * r + gb * g + bb * b]);
            };
        },
    });

const gamutTest = (space: ColorSpace, epsilon: number) => {
    const bounds = Record.values(space.coords).map(({ range = [Number.NEGATIVE_INFINITY, Number.POSITIVE_INFINITY] }) => range);
    return (coords: Coords) => (space.gamutSpace === space ? bounds.every(([low, high], axis) => (coords[axis] ?? low) >= low - epsilon && (coords[axis] ?? high) <= high + epsilon) : space.inGamut(coords, { epsilon }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Bitmap };
