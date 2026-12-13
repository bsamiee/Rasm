import { Length } from '@rasm/vector/primitives/length';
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
const POINTS_PER_INCH = Length.to({ _tag: 'Absolute', value: 1, unit: 'in' }, 'pt');

// --- [MODELS] --------------------------------------------------------------------------

const Resolution = Schema.Finite.check(Schema.isGreaterThan(0));

class Options extends Schema.Opaque<Options>()(Schema.Struct({ resolution: Resolution, colorSpace: Schema.Literals(Struct.keys(SPACES)), alpha: Schema.optionalKey(Schema.Boolean) })) {}

class Bitmap extends Schema.Opaque<Bitmap>()(
    Schema.Struct({
        data: Schema.instanceOf<abstract new () => Uint8ClampedArray<ArrayBuffer>>(Uint8ClampedArray).pipe(Transferable.schema((data) => [data.buffer])),
        width: Schema.Natural,
        height: Schema.Natural,
        resolution: Schema.Struct({ x: Resolution, y: Resolution }),
    }).check(Schema.makeFilter(({ data, width, height }) => data.length === width * height * RGBA.length || `expected ${width * height * RGBA.length} samples (${width}x${height}x${RGBA.length}), got ${data.length}`)),
) {}

const Format = Schema.TaggedUnion({ Png: {}, Jpeg: { quality: Schema.Finite }, Pam: {} });

// --- [COMPOSITION] ---------------------------------------------------------------------

const decodeOptions = Schema.decodeEffect(Options);

const Raster = {
    Options,
    Bitmap,
    Format,
    list: (document: PDFDocument, index: number, { annotations }: Pick<Page, 'annotations'> = {}) => Effect.flatMap(Document.page(document, index), (page) => Document.acquire(() => page.toDisplayList(annotations), `page ${index + 1} display list`)),
    render: Effect.fn('Raster.render')(function* (source: Page | DisplayList, options: Options) {
        const { resolution, colorSpace, alpha } = yield* decodeOptions(options);
        const mupdf = yield* Document.mupdf;
        const scale = mupdf.Matrix.scale(resolution / POINTS_PER_INCH, resolution / POINTS_PER_INCH);
        const space = SPACES[colorSpace](mupdf.ColorSpace);
        return yield* (
            'document' in source
                ? Effect.flatMap(Document.page(source.document, source.index), (page) => Document.acquire(() => page.toPixmap(scale, space, alpha, source.annotations, source.usage, source.box), `page ${source.index + 1} raster`))
                : Document.acquire(() => source.toPixmap(scale, space, alpha), 'display list raster')
        ).pipe(Effect.tap((pixmap) => Effect.sync(() => pixmap.setResolution(resolution, resolution))));
    }),
    bitmap: Effect.fn('Raster.bitmap')(function* (pixmap: Pixmap) {
        const mupdf = yield* Document.mupdf;
        const rgb = yield* Document.acquire(() => pixmap.convertToColorSpace(mupdf.ColorSpace.DeviceRGB, true), 'RGB bitmap');
        const width = rgb.getWidth();
        const height = rgb.getHeight();
        const stride = rgb.getStride();
        const components = rgb.getNumberOfComponents();
        const alpha = rgb.getAlpha() !== 0;
        const samples = rgb.getPixels();
        const scales = alpha ? Float64Array.from({ length: OPAQUE + 1 }, (_, opacity) => Number.divide(OPAQUE, opacity).pipe(Option.getOrElse(() => 0))) : undefined;
        return Bitmap.make({
            data: Uint8ClampedArray.from({ length: width * height * RGBA.length }, (_, index) => {
                const channel = index % RGBA.length;
                const pixel = (index - channel) / RGBA.length;
                const at = Math.floor(pixel / width) * stride + (pixel % width) * components;
                const opacity = scales === undefined ? OPAQUE : (samples[at + components - 1] ?? 0);
                const sample = samples[at + channel] ?? 0;
                const factor = scales === undefined ? 1 : (scales[opacity] ?? 0);
                return channel === RGBA.length - 1 ? opacity : sample * factor;
            }),
            width,
            height,
            resolution: { x: pixmap.getXResolution(), y: pixmap.getYResolution() },
        });
    }, Effect.scoped),
    encode: (pixmap: Pixmap, format: typeof Format.Type): Effect.Effect<Uint8Array, PdfError> =>
        Effect.try({
            try: () =>
                Format.match(format, {
                    Png: () => pixmap.asPNG(),
                    Jpeg: ({ quality }) => pixmap.asJPEG(quality, true),
                    Pam: () => pixmap.asPAM(),
                }),
            catch: PdfError.from({ _tag: 'Engine', engine: 'mupdf' }, `${format._tag} encoding`),
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Raster };
