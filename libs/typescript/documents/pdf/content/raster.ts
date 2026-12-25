import { Length } from '@rasm/vector/primitives/length';
import { Effect, Number, Option, Schema, Struct } from 'effect';
import { Transferable } from 'effect/workers';
import type { ColorSpace, ColorSpaceType, DisplayList, PageBox, PDFDocument, Pixmap } from 'mupdf';
import { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const SPACES = { Gray: ({ DeviceGray }) => DeviceGray, RGB: ({ DeviceRGB }) => DeviceRGB, BGR: ({ DeviceBGR }) => DeviceBGR, CMYK: ({ DeviceCMYK }) => DeviceCMYK, Lab: ({ Lab }) => Lab } satisfies Partial<Record<ColorSpaceType, (spaces: typeof ColorSpace) => ColorSpace>>;
const RGBA = ['red', 'green', 'blue', 'alpha'] as const;
const OPAQUE = 2 ** (8 * Uint8ClampedArray.BYTES_PER_ELEMENT) - 1;
const STRAIGHT_ALPHA = Float64Array.from({ length: OPAQUE + 1 }, (_, opacity) => Number.divide(OPAQUE, opacity).pipe(Option.getOrElse(() => 0)));
const POINTS_PER_INCH = Length.to({ _tag: 'Absolute', value: 1, unit: 'in' }, 'pt');

// --- [TYPES] ---------------------------------------------------------------------------

type Page = { readonly document: PDFDocument; readonly index: number; readonly box?: PageBox; readonly usage?: 'View' | 'Print' | 'Export'; readonly annotations?: boolean };

const Resolution = Schema.Finite.check(Schema.isGreaterThan(0));

const Options = Schema.Struct({ resolution: Resolution, colorSpace: Schema.Literals(Struct.keys(SPACES)), alpha: Schema.optionalKey(Schema.Boolean) });

const Bitmap = Schema.Struct({ data: Schema.instanceOf<abstract new () => Uint8ClampedArray<ArrayBuffer>>(Uint8ClampedArray).pipe(Transferable.schema((data) => [data.buffer])), width: Schema.Natural, height: Schema.Natural, resolution: Schema.Struct({ x: Resolution, y: Resolution }) }).check(
    Schema.makeFilter(({ data, width, height }) => data.length === width * height * RGBA.length || `expected ${width * height * RGBA.length} samples (${width}x${height}x${RGBA.length}), got ${data.length}`),
);

const Format = Schema.TaggedUnion({ Png: {}, Jpeg: { quality: Schema.Finite }, Pam: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOptions = Schema.decodeEffect(Options);

const Raster = {
    Options,
    Bitmap,
    Format,
    list: (document: PDFDocument, index: number, { annotations }: Pick<Page, 'annotations'> = {}) => Effect.flatMap(Document.page(document, index), (page) => Document.acquire(() => page.toDisplayList(annotations), `page ${index + 1} display list`)),
    render: Effect.fn('Raster.render')(function* (source: Page | DisplayList, options: typeof Options.Type) {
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
        const components = rgb.getNumberOfComponents();
        const alpha = rgb.getAlpha() !== 0;
        const samples = rgb.getPixels();
        const padding = rgb.getStride() - width * components;
        const data = new Uint8ClampedArray(width * height * RGBA.length);
        new Uint32Array(data.buffer).forEach((_, pixel) => {
            const from = pixel * components + Math.floor(pixel / width) * padding;
            const to = pixel * RGBA.length;
            const opacity = alpha ? (samples[from + components - 1] ?? 0) : OPAQUE;
            const scale = STRAIGHT_ALPHA[opacity] ?? 0;
            data[to] = (samples[from] ?? 0) * scale;
            data[to + 1] = (samples[from + 1] ?? 0) * scale;
            data[to + 2] = (samples[from + 2] ?? 0) * scale;
            data[to + 3] = opacity;
        });
        return Bitmap.make({ data, width, height, resolution: { x: pixmap.getXResolution(), y: pixmap.getYResolution() } });
    }, Effect.scoped),
    encode: (pixmap: Pixmap, format: typeof Format.Type): Effect.Effect<Uint8Array, PdfError> =>
        Effect.try({ try: () => Format.match(format, { Png: () => pixmap.asPNG(), Jpeg: ({ quality }) => pixmap.asJPEG(quality, true), Pam: () => pixmap.asPAM() }), catch: PdfError.from({ _tag: 'Engine', engine: 'mupdf' }, `${format._tag} encoding`) }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Raster };
