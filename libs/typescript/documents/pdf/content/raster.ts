import { Effect, Number, Option, Schema, Struct } from 'effect';
import type { ColorSpace, ColorSpaceType, PDFDocument, Pixmap } from 'mupdf';
import { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPACES = {
    Gray: ({ DeviceGray }) => DeviceGray,
    RGB: ({ DeviceRGB }) => DeviceRGB,
    BGR: ({ DeviceBGR }) => DeviceBGR,
    CMYK: ({ DeviceCMYK }) => DeviceCMYK,
    Lab: ({ Lab }) => Lab,
} satisfies Partial<Record<ColorSpaceType, (spaces: typeof ColorSpace) => ColorSpace>>;
const RGBA = ['red', 'green', 'blue', 'alpha'] as const;
const OPAQUE = 2 ** (8 * Uint8ClampedArray.BYTES_PER_ELEMENT) - 1;

// --- [MODELS] --------------------------------------------------------------------------

const Resolution = Schema.Finite.check(Schema.isGreaterThan(0));

const Pixels = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        resolution: Resolution,
        colorSpace: Schema.Literals(Struct.keys(SPACES)),
        box: Schema.optionalKey(Document.Boundary),
        alpha: Schema.optionalKey(Schema.Boolean),
        usage: Schema.optionalKey(Schema.Literals(['View', 'Print', 'Export'])),
        annotations: Schema.optionalKey(Schema.Boolean),
    }),
) {}

class Bitmap extends Schema.Opaque<Bitmap>()(
    Schema.Struct({
        data: Schema.instanceOf<abstract new () => Uint8ClampedArray>(Uint8ClampedArray),
        width: Pixels,
        height: Pixels,
        resolution: Schema.Struct({ x: Resolution, y: Resolution }),
    }).check(Schema.makeFilter(({ data, width, height }) => data.length === width * height * RGBA.length || `${data.length} samples hold no ${width}x${height} bitmap of ${RGBA.length} channels`)),
) {}

const Format = Schema.TaggedUnion({ Png: {}, Jpeg: { quality: Schema.Finite }, Pam: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const render = Effect.fn('Raster.render')(function* (document: PDFDocument, index: number, options: Options) {
    const { resolution, colorSpace, box, alpha, usage, annotations } = yield* Schema.decodeEffect(Options)(options);
    const mupdf = yield* Document.mupdf;
    const page = yield* Document.page(document, index);
    const scale = resolution / 72;
    return yield* Document.acquire(() => page.toPixmap(mupdf.Matrix.scale(scale, scale), SPACES[colorSpace](mupdf.ColorSpace), alpha, annotations, usage, box), `page ${index + 1} raster`).pipe(Effect.tap((pixmap) => Effect.sync(() => pixmap.setResolution(resolution, resolution))));
});

const bitmap = Effect.fn('Raster.bitmap')(function* (pixmap: Pixmap) {
    const mupdf = yield* Document.mupdf;
    const rgb = yield* Document.acquire(() => pixmap.convertToColorSpace(mupdf.ColorSpace.DeviceRGB, true), 'RGB bitmap');
    const width = rgb.getWidth();
    const height = rgb.getHeight();
    const stride = rgb.getStride();
    const components = rgb.getNumberOfComponents();
    const alpha = rgb.getAlpha() !== 0;
    const samples = rgb.getPixels();
    return Bitmap.make({
        data: new Uint8ClampedArray(width * height * RGBA.length).map((_, index) => {
            const channel = index % RGBA.length;
            const pixel = (index - channel) / RGBA.length;
            const at = Math.floor(pixel / width) * stride + (pixel % width) * components;
            const coverage = alpha ? (samples[at + components - 1] ?? 0) : OPAQUE;
            return channel === RGBA.length - 1 ? coverage : Option.getOrElse(Number.divide((samples[at + channel] ?? 0) * OPAQUE, coverage), () => 0);
        }),
        width,
        height,
        resolution: { x: pixmap.getXResolution(), y: pixmap.getYResolution() },
    });
}, Effect.scoped);

const encode = (pixmap: Pixmap, format: typeof Format.Type): Effect.Effect<Uint8Array, PdfError> =>
    Effect.try({
        try: () =>
            Format.match(format, {
                Png: () => pixmap.asPNG(),
                Jpeg: ({ quality }) => pixmap.asJPEG(quality, true),
                Pam: () => pixmap.asPAM(),
            }),
        catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf' }, `${format._tag} encoding`),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Raster = { Options, Bitmap, Format, render, bitmap, encode } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Raster };
