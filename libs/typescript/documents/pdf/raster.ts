import { Effect, Schema, Struct } from 'effect';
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

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        resolution: Schema.Finite.check(Schema.isGreaterThan(0)),
        colorSpace: Schema.Literals(Struct.keys(SPACES)),
        box: Schema.optionalKey(Document.Boundary),
        alpha: Schema.optionalKey(Schema.Boolean),
        usage: Schema.optionalKey(Schema.Literals(['View', 'Print', 'Export'])),
        annotations: Schema.optionalKey(Schema.Boolean),
    }),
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

const Raster = { Options, Format, render, encode } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Raster };
