import { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Array, Cause, Chunk, Data, Effect, Filter, HashSet, Match, MutableRef, Option, Order, Predicate, Record, Schema, String, Struct } from 'effect';
import type { BlendMode, ColorSpace, ColorSpaceType, Image, Matrix, PDFAnnotationType, PDFDocument, PDFObject, PDFPage, Rect } from 'mupdf';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { PdfObject } from '#/pdf-object';

// --- [TYPES] ---------------------------------------------------------------------------

type Mark = Data.TaggedEnum<{
    Paint: { readonly bounds: Box; readonly space: Option.Option<typeof Space.Type>; readonly alpha: number; readonly width: Option.Option<number> };
    Image: { readonly bounds: Box; readonly alpha: number; readonly image: Image; readonly facts: ImageFacts; readonly resolution: Inventory['images'][number]['resolution'] };
    Group: TransparencyGroup & { readonly bounds: Box; readonly alpha: number };
    Mask: { readonly bounds: Box };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBSET = /^[A-Z]{6}\+/u;
const POINTS_PER_INCH = Length.to({ _tag: 'Absolute', value: 1, unit: 'in' }, 'pt');
const UNIT: Rect = [0, 0, 1, 1];
const PROGRAMS = [['CharProcs'], ['FontDescriptor', 'FontFile'], ['FontDescriptor', 'FontFile2'], ['FontDescriptor', 'FontFile3']] as const;
const DEVICE = {
    Gray: ({ DeviceGray }) => DeviceGray,
    RGB: ({ DeviceRGB }) => DeviceRGB,
    CMYK: ({ DeviceCMYK }) => DeviceCMYK,
} satisfies Partial<Record<ColorSpaceType, (spaces: typeof ColorSpace) => ColorSpace>>;
const FILTERS = {
    ASCIIHexDecode: Option.none(),
    ASCII85Decode: Option.none(),
    LZWDecode: Option.none(),
    FlateDecode: Option.none(),
    BrotliDecode: Option.none(),
    RunLengthDecode: Option.none(),
    CCITTFaxDecode: Option.none(),
    JBIG2Decode: Option.none(),
    DCTDecode: Option.some('image/jpeg'),
    JPXDecode: Option.some('image/jp2'),
    Crypt: Option.none(),
} as const satisfies Record<string, Option.Option<'image/jpeg' | 'image/jp2'>>;
const BLENDS = {
    Normal: true,
    Multiply: true,
    Screen: true,
    Overlay: true,
    Darken: true,
    Lighten: true,
    ColorDodge: true,
    ColorBurn: true,
    HardLight: true,
    SoftLight: true,
    Difference: true,
    Exclusion: true,
    Hue: true,
    Saturation: true,
    Color: true,
    Luminosity: true,
} as const satisfies Record<BlendMode, true>;
const ANNOTATIONS = {
    Text: true,
    Link: true,
    FreeText: true,
    Line: true,
    Square: true,
    Circle: true,
    Polygon: true,
    PolyLine: true,
    Highlight: true,
    Underline: true,
    Squiggly: true,
    StrikeOut: true,
    Caret: true,
    Stamp: true,
    Ink: true,
    Popup: true,
    FileAttachment: true,
    Sound: true,
    Movie: true,
    Screen: true,
    Widget: true,
    PrinterMark: true,
    TrapNet: true,
    Watermark: true,
    '3D': true,
    Redact: true,
    Projection: true,
    RichMedia: true,
} as const satisfies Record<PDFAnnotationType, true>;

// --- [MODELS] --------------------------------------------------------------------------

const Mark = Data.taggedEnum<Mark>();

const Space = Schema.TaggedUnion({
    Device: { model: Schema.Literals(Struct.keys(DEVICE)) },
    CIEBased: { model: Schema.Literals(['Gray', 'RGB', 'CMYK', 'Lab']) },
    Indexed: {},
    Separation: {},
    DeviceN: { colorants: Schema.Int },
});

const StreamFilter = Schema.Literals(Struct.keys(FILTERS));

const Source = Schema.TaggedUnion({
    XObject: { object: Schema.Int, resource: Schema.String, filters: Schema.Array(StreamFilter) },
    Inline: {},
});

const Subtype = Schema.Literals(['Type1', 'MMType1', 'TrueType', 'Type3', 'CIDFontType0', 'CIDFontType2']);

const OverprintMode = Schema.Literals([0, 1]);

class TransparencyGroup extends Schema.Opaque<TransparencyGroup>()(Schema.Struct({ isolated: Schema.Boolean, knockout: Schema.Boolean, blend: Schema.Literals(Struct.keys(BLENDS)) })) {}

class ImageFacts extends Schema.Opaque<ImageFacts>()(Schema.Struct({ width: Schema.Int, height: Schema.Int, bitsPerComponent: Schema.Int, components: Schema.Int, colorSpace: Schema.Option(Space), mask: Schema.Boolean })) {}

class PageFacts extends Schema.Opaque<PageFacts>()(
    Schema.Struct({
        boundaries: Schema.Record(Document.Boundary, Box),
        declared: Schema.ReadonlySet(Document.Boundary),
        rotation: Schema.Literals([0, 90, 180, 270]),
        label: Schema.String,
        annotations: Schema.Array(Schema.Struct({ type: Schema.Literals(Struct.keys(ANNOTATIONS)), bounds: Box, contents: Schema.Option(Schema.String), author: Schema.Option(Schema.String) })),
    }),
) {}

class Inventory extends Schema.Class<Inventory, { readonly brand: unique symbol }>('Inventory')({
    ...PageFacts.fields,
    fonts: Schema.Array(Schema.Struct({ resource: Schema.String, baseFont: Schema.Option(Schema.String), subtype: Schema.Option(Subtype), embedded: Schema.Boolean, subset: Schema.Boolean, toUnicode: Schema.Boolean })),
    images: Schema.Array(
        Schema.Struct({
            ...ImageFacts.fields,
            resolution: Schema.Struct({ x: Schema.Finite.check(Schema.isGreaterThan(0)), y: Schema.Finite.check(Schema.isGreaterThan(0)) }),
            source: Source,
        }),
    ),
    colorSpaces: Schema.Array(Space),
    spots: Schema.ReadonlySet(Schema.String),
    transparency: Schema.Struct({
        softMask: Schema.Boolean,
        blendModes: Schema.ReadonlySet(TransparencyGroup.fields.blend),
        alpha: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })),
        groups: Schema.Array(TransparencyGroup),
    }),
    overprint: Schema.Struct({ fill: Schema.Boolean, stroke: Schema.Boolean, modes: Schema.ReadonlySet(OverprintMode) }),
    strokes: Schema.Array(Schema.Struct({ width: Box.Extent, bounds: Box })),
    painted: Schema.Option(Box),
}) {
    hairlines(width: number): Inventory['strokes'] {
        return this.strokes.filter((stroke) => stroke.width < width);
    }
    thinnest(): Option.Option<Inventory['strokes'][number]> {
        return Option.liftPredicate(this.strokes, Array.isReadonlyArrayNonEmpty).pipe(Option.map(Array.min(Order.mapInput(Order.Number, ({ width }: Inventory['strokes'][number]) => width))));
    }
    transparent(): boolean {
        return this.transparency.softMask || this.transparency.blendModes.size > 0 || this.transparency.alpha < 1;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSpace = Schema.decodeUnknownOption(Space);
const decodeOverprintMode = Schema.decodeUnknownOption(OverprintMode);
const decodeSubtype = Schema.decodeUnknownOption(Subtype);
const decodeInventory = Schema.decodeUnknownEffect(Inventory);
const decodePageFacts = Schema.decodeUnknownEffect(PageFacts);
const decodeImageFacts = Schema.decodeEffect(ImageFacts);

const expansion = ([a, b, c, d]: Matrix): number => Math.sqrt(Math.abs(a * d - b * c));

const family = (mupdf: Effect.Success<typeof Document.mupdf>, colorSpace: ColorSpace | null): Option.Option<typeof Space.Type> =>
    Option.fromNullishOr(colorSpace).pipe(
        Option.flatMap((painted) =>
            decodeSpace(
                Match.value(painted.getType()).pipe(
                    Match.when('Indexed', () => ({ _tag: 'Indexed' })),
                    Match.when('Separation', () => (painted.getNumberOfComponents() === 1 ? { _tag: 'Separation' } : { _tag: 'DeviceN', colorants: painted.getNumberOfComponents() })),
                    Match.orElse((model) => ({ _tag: Record.values(DEVICE).some((singleton) => singleton(mupdf.ColorSpace).pointer === painted.pointer) ? 'Device' : 'CIEBased', model })),
                ),
            ),
        ),
    );

const picture = (image: Image, colorSpace: Option.Option<typeof Space.Type>): ImageFacts => ({
    width: image.getWidth(),
    height: image.getHeight(),
    bitsPerComponent: image.getBitsPerComponent(),
    components: image.getNumberOfComponents(),
    colorSpace,
    mask: image.getImageMask(),
});

const isImage = (xobject: PDFObject): boolean => xobject.isStream() && xobject.get('Subtype').asName() === 'Image';

const colorants = (space: PDFObject): readonly string[] =>
    Option.match(
        Option.liftPredicate(space, (held) => held.isArray()),
        {
            onNone: () => [],
            onSome: (array) =>
                Match.value(array.get(0).asName()).pipe(
                    Match.when('Separation', () => [array.get(1).asName()]),
                    Match.when('DeviceN', () => Array.difference(PdfObject.names(array.get(1)), PdfObject.names(array.get(4, 'Process', 'Components')))),
                    Match.when('Indexed', () => colorants(array.get(1))),
                    Match.orElse(() => []),
                ),
        },
    );

const isSpot = Predicate.not(Schema.is(Schema.Literals(['Cyan', 'Magenta', 'Yellow', 'Black', 'All', 'None'])));

const reach = (held: HashSet.HashSet<number>, resources: PDFObject): readonly [HashSet.HashSet<number>, readonly PDFObject[]] => {
    const [visited, nested] = Array.mapAccum(
        [...PdfObject.entries(resources.get('XObject')), ...PdfObject.entries(resources.get('Pattern')), ...PdfObject.entries(resources.get('Font'))]
            .map(([, owner]) => owner)
            .concat(PdfObject.entries(resources.get('ExtGState')).map(([, graphics]) => graphics.get('SMask', 'G')))
            .filter((owner) => !owner.isNull() && !owner.get('Resources').isNull()),
        held,
        (seen, owner): readonly [HashSet.HashSet<number>, readonly PDFObject[]] => (owner.isIndirect() && HashSet.has(seen, owner.asIndirect()) ? [seen, []] : reach(owner.isIndirect() ? HashSet.add(seen, owner.asIndirect()) : seen, owner.get('Resources'))),
    );
    return [visited, [resources, ...nested.flat()]];
};

const readPageFacts = (loaded: PDFPage) => {
    const [a, b] = loaded.getTransform();
    return {
        boundaries: Document.boundaries(loaded),
        declared: new Set(Document.Boundary.literals.filter((boundary) => !loaded.getObject().getInheritable(boundary).isNull())),
        rotation: ((Math.round((Math.atan2(b, a) * 180) / Math.PI) % 360) + 360) % 360,
        label: loaded.getLabel(),
        annotations: loaded.getAnnotations().map((annotation) => ({
            type: annotation.getType(),
            bounds: Document.box.get(annotation.getBounds()),
            contents: Option.liftPredicate(annotation.getContents(), String.isNonEmpty),
            author: Option.liftPredicate(annotation.getAuthor(), String.isNonEmpty),
        })),
    };
};

const inventory = Effect.fn('Inspection.inventory')(function* (document: PDFDocument, index: number) {
    const subject = `page ${index + 1}`;
    const engine = PdfError.from({ _tag: 'Engine', engine: 'mupdf' }, subject);
    const mupdf = yield* Document.mupdf;
    const loaded = yield* Document.page(document, index);
    const read = yield* Effect.try({ try: () => readPageFacts(loaded), catch: engine });
    const drawn = MutableRef.make({ marks: Chunk.empty<Mark>(), clips: [Option.some(read.boundaries.MediaBox)], tiles: Array.empty<Rect>(), masks: Array.empty<Rect>() });
    const region = (rect: Rect): Option.Option<Box> => {
        const { clips, tiles } = MutableRef.get(drawn);
        return Array.last(clips).pipe(
            Option.flatten,
            Option.flatMap((clip) =>
                Array.last(tiles).pipe(
                    Option.getOrElse(() => rect),
                    Option.liftPredicate(Predicate.not(mupdf.Rect.isInfinite)),
                    Option.match({
                        onNone: () => Option.some(clip),
                        onSome: (finite) =>
                            Option.liftPredicate(finite, mupdf.Rect.isValid).pipe(
                                Option.flatMap((valid) => clip.intersect(Document.box.get(valid))),
                                Option.filter((visible) => !visible.isEmpty),
                            ),
                    }),
                ),
            ),
        );
    };
    const placement = (ctm: Matrix): Option.Option<Box> => Option.liftPredicate(ctm, (placed) => expansion(placed) > 0).pipe(Option.flatMap((placed) => region(mupdf.Rect.transform(UNIT, placed))));
    const record = (visible: Option.Option<Box>, mark: (bounds: Box) => Mark): void => {
        MutableRef.update(drawn, (held) => ({ ...held, marks: Array.isReadonlyArrayEmpty(held.masks) ? Option.match(visible, { onNone: () => held.marks, onSome: (bounds) => Chunk.append(held.marks, mark(bounds)) }) : held.marks }));
    };
    const clipTo = (visible: Option.Option<Box>): void => {
        MutableRef.update(drawn, (held) => ({ ...held, clips: Array.append(held.clips, visible) }));
    };
    const sample = ({ image, colorSpace, ctm, alpha }: { readonly image: Image; readonly colorSpace: Option.Option<typeof Space.Type>; readonly ctm: Matrix; readonly alpha: number }) =>
        record(placement(ctm), (bounds) => Mark.Image({ bounds, alpha, image, facts: picture(image, colorSpace), resolution: { x: (image.getWidth() * POINTS_PER_INCH) / Math.hypot(ctm[0], ctm[1]), y: (image.getHeight() * POINTS_PER_INCH) / Math.hypot(ctm[2], ctm[3]) } }));
    const device = yield* Document.acquire(
        () =>
            new mupdf.Device({
                fillPath: (path, _evenOdd, ctm, colorSpace, _color, alpha) => record(region(path.getBounds(null, ctm)), (bounds) => Mark.Paint({ bounds, space: family(mupdf, colorSpace), alpha, width: Option.none() })),
                strokePath: (path, state, ctm, colorSpace, _color, alpha) => record(region(path.getBounds(state, ctm)), (bounds) => Mark.Paint({ bounds, space: family(mupdf, colorSpace), alpha, width: Option.some(state.getLineWidth() * expansion(ctm)) })),
                fillText: (text, ctm, colorSpace, _color, alpha) => record(region(text.getBounds(null, ctm)), (bounds) => Mark.Paint({ bounds, space: family(mupdf, colorSpace), alpha, width: Option.none() })),
                strokeText: (text, state, ctm, colorSpace, _color, alpha) => record(region(text.getBounds(state, ctm)), (bounds) => Mark.Paint({ bounds, space: family(mupdf, colorSpace), alpha, width: Option.some(state.getLineWidth() * expansion(ctm)) })),
                fillShade: (shade, ctm, alpha) => record(region(mupdf.Rect.transform(shade.getBounds(), ctm)), (bounds) => Mark.Paint({ bounds, space: Option.none(), alpha, width: Option.none() })),
                fillImage: (image, ctm, alpha) => sample({ image, colorSpace: family(mupdf, image.getColorSpace()), ctm, alpha }),
                fillImageMask: (image, ctm, colorSpace, _color, alpha) => sample({ image, colorSpace: family(mupdf, colorSpace), ctm, alpha }),
                clipPath: (path, _evenOdd, ctm) => clipTo(region(path.getBounds(null, ctm))),
                clipStrokePath: (path, state, ctm) => clipTo(region(path.getBounds(state, ctm))),
                clipText: (text, ctm) => clipTo(region(text.getBounds(null, ctm))),
                clipStrokeText: (text, state, ctm) => clipTo(region(text.getBounds(state, ctm))),
                clipImageMask: (_image, ctm) => clipTo(placement(ctm)),
                popClip: () => {
                    MutableRef.update(drawn, (held) => ({ ...held, clips: Array.dropRight(held.clips, 1) }));
                },
                beginMask: (area) => {
                    record(region(area), (bounds) => Mark.Mask({ bounds }));
                    MutableRef.update(drawn, (held) => ({ ...held, masks: Array.append(held.masks, area) }));
                },
                endMask: () => {
                    MutableRef.update(drawn, (held) => ({ ...held, masks: Array.dropRight(held.masks, 1), clips: Array.append(held.clips, Array.last(held.clips).pipe(Option.flatten)) }));
                },
                beginGroup: (area, _colorSpace, isolated, knockout, blend, alpha) => record(region(area), (bounds) => Mark.Group({ bounds, isolated, knockout, blend, alpha })),
                beginTile: (area) => {
                    MutableRef.update(drawn, (held) => ({ ...held, tiles: Array.append(held.tiles, area) }));
                    return 0;
                },
                endTile: () => {
                    MutableRef.update(drawn, (held) => ({ ...held, tiles: Array.dropRight(held.tiles, 1) }));
                },
            }),
        `${subject} contents`,
    );
    yield* Effect.try({
        try: () => {
            loaded.runPageContents(device, mupdf.Matrix.identity);
            device.close();
        },
        catch: engine,
    });
    const marks = Chunk.toReadonlyArray(MutableRef.get(drawn).marks);
    const paints = Array.filterMap(marks, Filter.tagged('Paint'));
    const placed = Array.filterMap(marks, Filter.tagged('Image'));
    const groups = Array.filterMap(marks, Filter.tagged('Group'));
    const resources = yield* Effect.try({
        try: () => {
            const [, scopes] = reach(HashSet.empty(), loaded.getObject().getInheritable('Resources'));
            const states = scopes
                .flatMap((scope) => PdfObject.entries(scope.get('ExtGState')))
                .map(([, graphics]) => ({
                    stroke: graphics.get('OP').asBoolean(),
                    fill: Option.liftPredicate(graphics.get('op'), (op) => !op.isNull())
                        .pipe(Option.getOrElse(() => graphics.get('OP')))
                        .asBoolean(),
                    mode: decodeOverprintMode(graphics.get('OPM').valueOf()),
                }));
            return {
                fonts: Array.dedupe(
                    scopes
                        .flatMap((scope) => PdfObject.entries(scope.get('Font')))
                        .map(([resource, font]) =>
                            Option.liftPredicate(font.get('DescendantFonts', 0), (descendant) => !descendant.isNull()).pipe(
                                Option.getOrElse(() => font),
                                (program) => ({
                                    resource,
                                    baseFont: Option.liftPredicate(font.get('BaseFont').asName(), String.isNonEmpty),
                                    subtype: decodeSubtype(program.get('Subtype').asName()),
                                    embedded: PROGRAMS.some((path) => !program.get(...path).isNull()),
                                    subset: SUBSET.test(font.get('BaseFont').asName()),
                                    toUnicode: !font.get('ToUnicode').isNull(),
                                }),
                            ),
                        ),
                ),
                spots: new Set(
                    scopes
                        .flatMap((scope) => [
                            ...PdfObject.entries(scope.get('ColorSpace')).map(([, space]) => space),
                            ...PdfObject.entries(scope.get('XObject')).map(([, xobject]) => xobject.get('ColorSpace')),
                            ...PdfObject.entries(scope.get('Shading')).map(([, shading]) => shading.get('ColorSpace')),
                            ...PdfObject.entries(scope.get('Pattern')).map(([, pattern]) => pattern.get('Shading', 'ColorSpace')),
                        ])
                        .flatMap(colorants)
                        .filter(isSpot),
                ),
                overprint: {
                    fill: states.some(({ fill }) => fill),
                    stroke: states.some(({ stroke }) => stroke),
                    modes: new Set(states.filter(({ fill, stroke }) => fill || stroke).flatMap(({ mode }) => Option.toArray(mode))),
                },
                xobjects: Array.dedupeWith(
                    scopes
                        .flatMap((scope) => PdfObject.entries(scope.get('XObject')))
                        .filter(([, xobject]) => isImage(xobject))
                        .map(([resource, xobject]) => {
                            const filter = xobject.get('Filter');
                            return { xobject, width: xobject.get('Width').asNumber(), height: xobject.get('Height').asNumber(), source: { _tag: 'XObject', object: xobject.asIndirect(), resource, filters: filter.isName() ? [filter.asName()] : PdfObject.names(filter) } };
                        }),
                    (left, right) => left.source.object === right.source.object,
                ),
            };
        },
        catch: engine,
    });
    const sources = new Map(
        yield* Effect.forEach(
            resources.xobjects.filter(({ width, height, source }) => source.filters.includes('JPXDecode') || placed.some(({ facts }) => facts.width === width && facts.height === height)),
            ({ xobject, source }) => Document.acquire(() => document.loadImage(xobject), `${subject} image ${source.object}`).pipe(Effect.map(({ pointer }) => [pointer, source] as const)),
        ),
    );
    return yield* decodeInventory({
        ...read,
        ...Struct.omit(resources, ['xobjects']),
        images: placed.map(({ image, facts, resolution }) => ({ ...facts, resolution, source: sources.get(image.pointer) ?? { _tag: 'Inline' } })),
        colorSpaces: Array.dedupe(Array.getSomes([...paints.map(({ space }) => space), ...placed.map(({ facts }) => facts.colorSpace)])),
        transparency: {
            softMask: marks.some(Mark.$is('Mask')),
            blendModes: new Set(
                groups
                    .values()
                    .map(({ blend }) => blend)
                    .filter((blend) => blend !== mupdf.Device.BLEND_NORMAL),
            ),
            alpha: Array.min([1, ...[...paints, ...placed, ...groups].map(({ alpha }) => alpha)], Order.Number),
            groups: Array.dedupe(groups.map((group) => Struct.pick(group, Struct.keys(TransparencyGroup.fields)))),
        },
        strokes: paints.flatMap(({ width, bounds }) =>
            width.pipe(
                Option.map((points) => ({ width: points, bounds })),
                Option.toArray,
            ),
        ),
        painted: Box.unionAll([...paints, ...placed].map(({ bounds }) => bounds)),
    }).pipe(Effect.mapError(PdfError.from({ _tag: 'Malformed' }, subject)));
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Inspection = {
    Space,
    StreamFilter,
    Source,
    ImageFacts,
    PageFacts,
    Inventory,
    page: Effect.fn('Inspection.page')(function* (document: PDFDocument, index: number) {
        const subject = `page ${index + 1}`;
        const loaded = yield* Document.page(document, index);
        const read = yield* Effect.try({ try: () => readPageFacts(loaded), catch: PdfError.from({ _tag: 'Engine', engine: 'mupdf' }, subject) });
        return yield* decodePageFacts(read).pipe(Effect.mapError(PdfError.from({ _tag: 'Malformed' }, subject)));
    }, Effect.scoped),
    inventory,
    images: Effect.fn('Inspection.images')(function* (document: PDFDocument, index: number) {
        const mupdf = yield* Document.mupdf;
        const { images } = yield* inventory(document, index);
        return yield* Effect.forEach(Array.dedupe(Array.filterMap(images.map(Struct.get('source')), Filter.tagged('XObject'))), (source) =>
            Effect.gen(function* () {
                const subject = `image ${source.object}`;
                const engine = PdfError.from({ _tag: 'Engine', engine: 'mupdf' }, subject);
                const xobject = yield* Effect.try({ try: () => document.newIndirect(source.object), catch: engine });
                const image = yield* Document.acquire(() => document.loadImage(xobject), subject);
                const read = yield* Effect.try({ try: () => picture(image, family(mupdf, image.getColorSpace())), catch: engine });
                const original = yield* Option.liftPredicate(source.filters, Predicate.isTupleOf(1)).pipe(
                    Option.flatMap(([filter]) => FILTERS[filter]),
                    Option.map((media) => Document.acquire(() => xobject.readRawStream(), `${subject} stream`).pipe(Effect.map((raw) => ({ media, bytes: raw.asUint8Array().slice() })))),
                    Effect.transposeOption,
                );
                return { source, facts: yield* decodeImageFacts(read).pipe(Effect.mapError(PdfError.from({ _tag: 'Malformed' }, subject))), original };
            }),
        );
    }, Effect.scoped),
    pixmap: Effect.fn('Inspection.pixmap')(function* (document: PDFDocument, object: number) {
        const subject = `image ${object}`;
        const engine = PdfError.from({ _tag: 'Engine', engine: 'mupdf' }, subject);
        const xobject = yield* Effect.try({ try: () => document.newIndirect(object), catch: engine });
        yield* Effect.when(new Cause.NoSuchElementError(`object ${object} is not image XObject`), Effect.try({ try: () => !isImage(xobject), catch: engine }));
        const image = yield* Document.acquire(() => document.loadImage(xobject), subject);
        return yield* Document.acquire(() => image.toPixmap(), `${subject} pixmap`);
    }),
    document: (document: PDFDocument): Effect.Effect<readonly Inventory[], PdfError> => Effect.forEach(Document.indices(document), (index) => inventory(document, index)).pipe(Effect.catchTag('NoSuchElementError', Effect.die)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Inspection };
