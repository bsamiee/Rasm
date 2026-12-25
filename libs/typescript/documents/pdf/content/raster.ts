import { Length } from '@rasm/vector/primitives/length';
import { Effect, Predicate, Schema, Struct } from 'effect';
import { Transferable } from 'effect/workers';
import type { ColorSpace, ColorSpaceType, Pixmap } from 'mupdf';
import type { Document } from '#/document';
import { PdfError } from '#/errors';
import { Page } from '#/page';

// --- [VALUES] --------------------------------------------------------------------------

const SPACES = { Gray: ({ DeviceGray }) => DeviceGray, RGB: ({ DeviceRGB }) => DeviceRGB, BGR: ({ DeviceBGR }) => DeviceBGR, CMYK: ({ DeviceCMYK }) => DeviceCMYK, Lab: ({ Lab }) => Lab } satisfies Partial<Record<ColorSpaceType, (spaces: typeof ColorSpace) => ColorSpace>>;
const CHANNELS = 4;
const POINTS_PER_INCH = Length.to({ _tag: 'Absolute', value: 1, unit: 'in' }, 'pt');

// --- [TYPES] ---------------------------------------------------------------------------

type Library = Parameters<Parameters<Page['use']>[0]>[2];
type Own = Parameters<Parameters<Page['use']>[0]>[3];

const Resolution = Schema.Finite.check(Schema.isGreaterThan(0));

const Options = Schema.Struct({ resolution: Resolution, transparent: Schema.optionalKey(Schema.Boolean), box: Schema.optionalKey(Page.Boundary), usage: Schema.optionalKey(Schema.Literals(['View', 'Print', 'Export'])), annotations: Schema.optionalKey(Schema.Boolean) });

const Format = Schema.TaggedUnion({
    Png: { colorSpace: Schema.optionalKey(Schema.Literals(['Gray', 'RGB'])) },
    Jpeg: { colorSpace: Schema.optionalKey(Schema.Union([Schema.Literals(['Gray', 'RGB', 'CMYK']), Schema.Uint8Array])), quality: Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 100 })) },
    Pam: { colorSpace: Schema.optionalKey(Schema.Union([Schema.Literals(Struct.keys(SPACES)), Schema.Uint8Array])) },
});

class Raster extends Schema.Class<Raster, { readonly brand: unique symbol }>('Raster')(
    Schema.Struct({ data: Schema.instanceOf<abstract new () => Uint8ClampedArray<ArrayBuffer>>(Uint8ClampedArray).pipe(Transferable.schema((data) => [data.buffer])), width: Schema.Natural, height: Schema.Natural, x: Schema.Int, y: Schema.Int, resolution: Schema.Struct({ x: Resolution, y: Resolution }) }).check(
        Schema.makeFilter(({ data, width, height }) => data.length === width * height * CHANNELS || `expected ${width * height * CHANNELS} samples of ${width}x${height} pixels, got ${data.length}`),
    ),
) {
    static readonly Options = Options;
    static readonly Format = Format;

    static readonly render = Effect.fn('Raster.render')((page: Page, options: typeof Options.Type) => drawn(page, options, 'RGB', raster));

    static readonly encode = Effect.fn('Raster.encode')((page: Page, options: typeof Options.Type, format: typeof Format.Type) =>
        drawn(page, options, format.colorSpace ?? 'RGB', (pixmap) => Format.match(format, { Png: () => pixmap.asPNG(), Jpeg: ({ quality }) => pixmap.asJPEG(quality, true), Pam: () => pixmap.asPAM() })),
    );

    static readonly image = Effect.fn('Raster.image')((document: Document, object: number) => document.use(`image ${object}`, (pdf, library, own) => raster(own(own(pdf.loadImage(pdf.newIndirect(object))).toPixmap()), library, own), { _tag: 'Missing' }));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOptions = Schema.decodeEffect(Schema.toType(Options));

const drawn = <A>(page: Page, options: typeof Options.Type, colorSpace: keyof typeof SPACES | Uint8Array, read: (pixmap: Pixmap, library: Library, own: Own) => A): Effect.Effect<A, PdfError> =>
    decodeOptions(options).pipe(
        Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'raster options')),
        Effect.flatMap(({ resolution, transparent = false, box, usage, annotations }) =>
            page.use((loaded, _, library, own, content) => {
                const scale = library.Matrix.scale(resolution / POINTS_PER_INCH, resolution / POINTS_PER_INCH);
                const space = Predicate.isUint8Array(colorSpace) ? own(new library.ColorSpace(colorSpace, 'output profile')) : SPACES[colorSpace](library.ColorSpace);
                const pixmap = own(box === undefined && usage === undefined && annotations === undefined ? content.toPixmap(scale, space, transparent) : loaded.toPixmap(scale, space, transparent, annotations, usage, box));
                pixmap.setResolution(resolution, resolution);
                return read(pixmap, library, own);
            }),
        ),
    );

const raster = (pixmap: Pixmap, { ColorSpace: spaces, DrawDevice, Image, Matrix, Pixmap: Canvas }: Library, own: Own): Raster => {
    const placed = { width: pixmap.getWidth(), height: pixmap.getHeight(), x: pixmap.getX(), y: pixmap.getY() };
    const canvas = own(new Canvas(spaces.DeviceRGB, [placed.x, placed.y, placed.x + placed.width, placed.y + placed.height], true));
    canvas.clear();
    const device = own(new DrawDevice(Matrix.identity, canvas));
    device.fillImage(own(new Image(pixmap)), [placed.width, 0, 0, placed.height, placed.x, placed.y], 1);
    device.close();
    return Raster.make({ ...placed, data: new Uint8ClampedArray(canvas.asPAM().subarray(-placed.width * placed.height * CHANNELS)), resolution: { x: pixmap.getXResolution(), y: pixmap.getYResolution() } });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Raster };
