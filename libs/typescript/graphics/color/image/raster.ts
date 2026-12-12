import { type ColorSpace, type PlainColorObject, RGBColorSpace, spaces, to } from 'colorjs.io/fn';
import { Array, Function, Number, Record, Result, Schema } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Permutation<U extends string, K extends U = U> = [U] extends [never] ? readonly [] : K extends K ? readonly [K, ...Permutation<Exclude<U, K>>] : never;

type RasterArray = Uint8Array | Uint8ClampedArray | Uint16Array | Float16Array | Float32Array;

type Samples<A extends RasterArray> = { new (length: number): A; from(source: ArrayLike<number>): A; readonly BYTES_PER_ELEMENT: number };

// --- [SAMPLES] -------------------------------------------------------------------------

const integer = <A extends RasterArray>(array: Samples<A>) => {
    const scale = 2 ** (8 * array.BYTES_PER_ELEMENT) - 1;
    const bounds = { minimum: 0, maximum: scale };
    return { array, scale, quantize: (value: number) => Math.round(Number.clamp(value * scale, bounds)) };
};

const float = <A extends RasterArray>(array: Samples<A>) => ({ array, scale: 1, quantize: Function.identity<number> });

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
const Opaque = Schema.TemplateLiteralParser([Rgb, Rgb, Rgb]).pipe(Schema.refine((order): order is Permutation<typeof Rgb.Type> => Array.dedupe(order).length === order.length, { expected: 'permutation of r, g and b' }));
const Associated = Schema.TemplateLiteralParser([Rgba, Rgba, Rgba, Rgba]).pipe(Schema.refine((order): order is Permutation<typeof Rgba.Type> => Array.dedupe(order).length === order.length, { expected: 'permutation of r, g, b and a' }));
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
            ColorError.from({ _tag: 'Parse' }, colorSpace),
        ).pipe(Result.flatMap((space) => Result.try({ try: () => Raster.make({ width, height, space, channels: Channels.cases.Straight.make({ order: Rgba.literals }), data }), catch: ColorError.from({ _tag: 'Codec' }, 'ImageData') })));

    // --- [SAMPLES]

    static readonly scale = (data: Raster['data']): number => SAMPLES[data[Symbol.toStringTag]].scale;

    static readonly ramps = Array.flatMap(
        Array.makeBy(SAMPLES.Uint8Array.scale + 1, (step) => (SAMPLES.Uint8Array.scale - step) / SAMPLES.Uint8Array.scale),
        (level) =>
            [
                [level, 0, 0],
                [0, level, 0],
                [0, 0, level],
                [level, level, level],
            ] as const,
    );

    // --- [CONVERSIONS]

    toPlain(): readonly PlainColorObject[] {
        const reader = pixelReader(this, Raster.scale(this.data));
        return Array.makeBy(this.width * this.height, (pixel) => reader(pixel * this.channels.order.length));
    }

    map(space: ColorSpace, transform: (plain: PlainColorObject) => PlainColorObject): Raster {
        const row = SAMPLES[this.data[Symbol.toStringTag]];
        const { order } = this.channels;
        const stride = order.length;
        const premultiplied = Channels.guards.Premultiplied(this.channels);
        const pixels = this.width * this.height;
        const ArrayType = row.array;
        const output = new ArrayType(pixels * stride);
        const slots = order.map((channel) => Rgba.literals.indexOf(channel));
        const reader = pixelReader(this, row.scale);
        forEachPixel(output, pixels, (pixel) => {
            const base = pixel * stride;
            const mapped = transform(reader(base));
            const outAlpha = mapped.alpha ?? 1;
            const factor = premultiplied ? outAlpha : 1;
            const [mr, mg, mb] = mapped.coords;
            const values = [(mr ?? 0) * factor, (mg ?? 0) * factor, (mb ?? 0) * factor, outAlpha] as const;
            slots.forEach((slot, offset) => {
                output[base + offset] = row.quantize(values[slot] ?? 0);
            });
        });
        return Raster.make({ ...this, space, data: output });
    }

    to(space: RGBColorSpace, mapping: Parameters<typeof Color.gamutMapping>[0] = {}): Raster {
        const mapped = Color.gamutMapping(mapping, space);
        return this.map(space, (plain) => to(mapped(plain), space));
    }

    // --- [LAYOUT]

    reorder(order: Raster['channels']['order']): Raster {
        const row = SAMPLES[this.data[Symbol.toStringTag]];
        const sourceOrder: readonly (typeof Rgba.Type)[] = this.channels.order;
        const sourceStride = sourceOrder.length;
        const targetStride = order.length;
        const pixels = this.width * this.height;
        const ArrayType = row.array;
        const output = new ArrayType(pixels * targetStride);
        const positions = order.map((channel) => sourceOrder.indexOf(channel));
        forEachPixel(output, pixels, (pixel) => {
            const srcBase = pixel * sourceStride;
            const dstBase = pixel * targetStride;
            positions.forEach((pos, offset) => {
                output[dstBase + offset] = pos === -1 ? row.scale : (this.data[srcBase + pos] ?? 0);
            });
        });
        return Raster.make({
            ...this,
            channels: isAssociated(order) ? Channels.matchOrElse(this.channels, { Premultiplied: () => Channels.cases.Premultiplied.make({ order }) }, () => Channels.cases.Straight.make({ order })) : Channels.cases.Opaque.make({ order }),
            data: output,
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAssociated = Schema.is(Associated);

const pixelReader = (raster: Raster, scale: number) => {
    const channels: readonly string[] = raster.channels.order;
    const rIdx = channels.indexOf('r');
    const gIdx = channels.indexOf('g');
    const bIdx = channels.indexOf('b');
    const aIdx = channels.indexOf('a');
    const premultiplied = Channels.guards.Premultiplied(raster.channels);
    const source = raster.data;
    const channelAt = (index: number, base: number) => (index === -1 ? 1 : (source[base + index] ?? 0) / scale);
    return (base: number): PlainColorObject => {
        const alpha = channelAt(aIdx, base);
        const r = channelAt(rIdx, base);
        const g = channelAt(gIdx, base);
        const b = channelAt(bIdx, base);
        const divisor = premultiplied ? alpha : 1;
        return { space: raster.space, coords: divisor === 0 ? [0, 0, 0] : [r / divisor, g / divisor, b / divisor], alpha };
    };
};

const forEachPixel = (output: RasterArray, pixels: number, body: (pixel: number) => void) => {
    Uint8Array.prototype.forEach.call(output.subarray(0, pixels), (_, pixel) => body(pixel));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Raster };
