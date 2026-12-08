import { Effect, Number, Option, Schema, Struct } from 'effect';
import { Transferable } from 'effect/workers';
import type { ColorSpace, ColorSpaceType, DisplayList, PageBox, PDFDocument, Pixmap } from 'mupdf';
import { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Page = { readonly document: PDFDocument; readonly index: number; readonly box?: PageBox; readonly usage?: 'View' | 'Print' | 'Export'; readonly annotations?: boolean };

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

class Options extends Schema.Opaque<Options>()(Schema.Struct({ resolution: Resolution, colorSpace: Schema.Literals(Struct.keys(SPACES)), alpha: Schema.optionalKey(Schema.Boolean) })) {}

class Bitmap extends Schema.Opaque<Bitmap>()(
    Schema.Struct({
        data: Schema.instanceOf<abstract new () => Uint8ClampedArray<ArrayBuffer>>(Uint8ClampedArray).pipe(Transferable.schema((data) => [data.buffer])),
        width: Pixels,
        height: Pixels,
        resolution: Schema.Struct({ x: Resolution, y: Resolution }),
    }).check(Schema.makeFilter(({ data, width, height }) => data.length === width * height * RGBA.length || `${data.length} samples hold no ${width}x${height} bitmap of ${RGBA.length} channels`)),
) {}

const Format = Schema.TaggedUnion({ Png: {}, Jpeg: { quality: Schema.Finite }, Pam: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const list = (document: PDFDocument, index: number, { annotations }: Pick<Page, 'annotations'> = {}) => Effect.flatMap(Document.page(document, index), (page) => Document.acquire(() => page.toDisplayList(annotations), `page ${index + 1} display list`));

const render = Effect.fn('Raster.render')(function* (source: Page | DisplayList, options: Options) {
    const { resolution, colorSpace, alpha } = yield* Schema.decodeEffect(Options)(options);
    const mupdf = yield* Document.mupdf;
    const scale = mupdf.Matrix.scale(resolution / 72, resolution / 72);
    const space = SPACES[colorSpace](mupdf.ColorSpace);
    return yield* (
        'document' in source
            ? Effect.flatMap(Document.page(source.document, source.index), (page) => Document.acquire(() => page.toPixmap(scale, space, alpha, source.annotations, source.usage, source.box), `page ${source.index + 1} raster`))
            : Document.acquire(() => source.toPixmap(scale, space, alpha), 'display list raster')
    ).pipe(Effect.tap((pixmap) => Effect.sync(() => pixmap.setResolution(resolution, resolution))));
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

const Raster = { Options, Bitmap, Format, list, render, bitmap, encode } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Raster };
