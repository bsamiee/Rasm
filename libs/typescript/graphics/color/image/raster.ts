import { ColorSpace, type PlainColorObject, type RGBColorSpace, spaces, to } from 'colorjs.io/fn';
import { Array, Equal, Function, Number, Option, Record, Result, Schema } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Permutation<U extends string, K extends U = U> = [U] extends [never] ? readonly [] : K extends K ? readonly [K, ...Permutation<Exclude<U, K>>] : never;

type RasterArray = Uint8Array | Uint8ClampedArray | Uint16Array | Float16Array | Float32Array;

type Samples<A extends RasterArray> = { new (length: number): A; readonly BYTES_PER_ELEMENT: number };

const integer = <A extends RasterArray>(TypedArray: Samples<A>) => {
    const scale = 2 ** (8 * TypedArray.BYTES_PER_ELEMENT) - 1;
    const bounds = { minimum: 0, maximum: scale };
    return { TypedArray, scale, quantize: (value: number) => Math.round(Number.clamp(value * scale, bounds)) };
};

const float = <A extends RasterArray>(TypedArray: Samples<A>) => ({ TypedArray, scale: 1, quantize: Function.identity<number> });

const SAMPLES = { Uint8Array: integer<Uint8Array>(Uint8Array), Uint8ClampedArray: integer<Uint8ClampedArray>(Uint8ClampedArray), Uint16Array: integer<Uint16Array>(Uint16Array), Float16Array: float<Float16Array>(Float16Array), Float32Array: float<Float32Array>(Float32Array) };

const Rgb = Schema.Literals(['r', 'g', 'b']);
const Rgba = Schema.Literals([...Rgb.literals, 'a']);
const Pixels = Schema.Int.check(Schema.isGreaterThan(0));
const Opaque = Schema.TemplateLiteralParser([Rgb, Rgb, Rgb]).pipe(Schema.refine((order): order is Permutation<typeof Rgb.Type> => Array.dedupe(order).length === order.length, { expected: 'permutation of r, g and b' }));
const Associated = Schema.TemplateLiteralParser([Rgba, Rgba, Rgba, Rgba]).pipe(Schema.refine((order): order is Permutation<typeof Rgba.Type> => Array.dedupe(order).length === order.length, { expected: 'permutation of r, g, b and a' }));
const Channels = Schema.TaggedUnion({ Opaque: { order: Opaque }, Straight: { order: Associated }, Premultiplied: { order: Associated } });

class Raster extends Schema.Class<Raster, { readonly brand: unique symbol }>('Raster')(
    Schema.Struct({ width: Pixels, height: Pixels, space: Color.fields.space, channels: Channels, data: Schema.Union(Record.values(SAMPLES).map(({ TypedArray }) => Schema.instanceOf(TypedArray))) }).check(
        Schema.makeFilter(({ width, height, channels: { order }, data }) => data.length === width * height * order.length || `${data.length} samples hold no ${width}x${height} ${order.join('')} raster`),
    ),
) {
    static readonly Channels = Channels;

    static readonly fromImageData = ({ width, height, data, colorSpace = spaces.sRGB.cssId }: { readonly width: number; readonly height: number; readonly data: Uint8ClampedArray | Float16Array; readonly colorSpace?: string }): Result.Result<Raster, ColorError> =>
        Result.fromNullishOr(ColorSpace.findFormat({ id: colorSpace, type: 'function' })?.space, ColorError.from({ _tag: 'Parse' }, colorSpace)).pipe(
            Result.flatMap((space) => Result.try({ try: () => Raster.make({ width, height, space, channels: Channels.cases.Straight.make({ order: Rgba.literals }), data }), catch: ColorError.from({ _tag: 'Codec' }, 'ImageData') })),
        );

    static readonly maxSample = (data: Raster['data']): number => SAMPLES[data[Symbol.toStringTag]].scale;

    toPlain(): readonly PlainColorObject[] {
        const reader = pixelReader(this);
        return Array.makeBy(this.width * this.height, (pixel) => reader(pixel * this.channels.order.length));
    }

    toImageData(): { readonly width: number; readonly height: number; readonly data: Uint8ClampedArray<ArrayBuffer>; readonly colorSpace: string } {
        const { width, height, space } = this;
        return { width, height, data: Uint8ClampedArray.from(draw(this, { channels: Channels.cases.Straight.make({ order: Rgba.literals }), samples: 'Uint8ClampedArray' })), colorSpace: space.cssId };
    }

    map(space: ColorSpace, transform: (plain: PlainColorObject) => PlainColorObject): Raster {
        return Raster.make({ ...this, space, data: draw(this, { channels: this.channels, samples: this.data[Symbol.toStringTag] }, transform) });
    }

    to(space: RGBColorSpace, mapping: Parameters<typeof Color.gamutMapping>[0] = {}): Raster {
        const mapped = Color.gamutMapping(mapping, space);
        return this.map(space, (plain) => {
            const held = mapped(plain);
            return held.space === space ? held : to(held, space);
        });
    }

    arrange({ channels = this.channels, samples = this.data[Symbol.toStringTag] }: { readonly channels?: Raster['channels'] | undefined; readonly samples?: keyof typeof SAMPLES | undefined }): Raster {
        return Equal.equals(channels, this.channels) && samples === this.data[Symbol.toStringTag] ? this : Raster.make({ ...this, channels, data: draw(this, { channels, samples }) });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const pixelReader = ({ channels, data, space }: Raster, premultiplied = Channels.guards.Premultiplied(channels)) => {
    const { scale } = SAMPLES[data[Symbol.toStringTag]];
    const [red, green, blue, cover] = Array.map(Rgba.literals, (channel) => Option.getOrUndefined(Array.findFirstIndex(channels.order, (held) => held === channel)));
    return (base: number): PlainColorObject => {
        const at = (slot?: number) => (slot === undefined ? 1 : (data[base + slot] ?? 0) / scale);
        const alpha = at(cover);
        const divisor = premultiplied ? alpha : 1;
        return { space, coords: divisor === 0 ? [0, 0, 0] : [at(red) / divisor, at(green) / divisor, at(blue) / divisor], alpha };
    };
};

const draw = (raster: Raster, { channels, samples }: { readonly channels: Raster['channels']; readonly samples: keyof typeof SAMPLES }, transform?: (plain: PlainColorObject) => PlainColorObject): RasterArray => {
    const { TypedArray, quantize } = SAMPLES[samples];
    const held = transform === undefined && Channels.guards.Premultiplied(raster.channels) && Channels.guards.Premultiplied(channels);
    const reader = held ? pixelReader(raster, false) : pixelReader(raster);
    const covered = !held && Channels.guards.Premultiplied(channels);
    const slots = channels.order.map((channel) => Rgba.literals.indexOf(channel));
    const pixels = raster.width * raster.height;
    const output = new TypedArray(pixels * slots.length);
    forEachPixel(output, pixels, (pixel) => {
        const plain = reader(pixel * raster.channels.order.length);
        const { coords, alpha } = transform === undefined ? plain : transform(plain);
        const cover = covered ? (alpha ?? 1) : 1;
        const values = [(coords[0] ?? 0) * cover, (coords[1] ?? 0) * cover, (coords[2] ?? 0) * cover, alpha ?? 1] as const;
        slots.forEach((slot, offset) => {
            output[pixel * slots.length + offset] = quantize(values[slot] ?? 0);
        });
    });
    return output;
};

const forEachPixel = (output: RasterArray, pixels: number, body: (pixel: number) => void) => {
    Uint8Array.prototype.forEach.call(output.subarray(0, pixels), (_, pixel) => body(pixel));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Raster };
