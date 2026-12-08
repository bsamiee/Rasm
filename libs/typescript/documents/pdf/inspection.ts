import { Box } from '@rasm/vector/box';
import { Array, Data, Effect, Filter, Match, Option, Order, Predicate, Schema, String } from 'effect';
import { type BlendMode, ColorSpace, Device, type Image, Matrix, Page, PDFAnnotation, type PDFDocument, type PDFObject, type PDFPage, Rect } from 'mupdf';
import { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Mark = Data.TaggedEnum<{
    Paint: { readonly bounds: Box; readonly space: Option.Option<typeof Space.Type>; readonly alpha: number; readonly width: Option.Option<number> };
    Image: { readonly bounds: Box; readonly alpha: number; readonly image: Inventory['images'][number] };
    Group: { readonly bounds: Box; readonly blend: BlendMode; readonly alpha: number };
    Mask: { readonly bounds: Box };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBSET = /^[A-Z]{6}\+/u;
const POINTS_PER_INCH = 72;
const UNIT: Rect = [0, 0, 1, 1];
const PROGRAMS = [['CharProcs'], ['FontDescriptor', 'FontFile'], ['FontDescriptor', 'FontFile2'], ['FontDescriptor', 'FontFile3']] as const;
const DEVICE = new Set([ColorSpace.DeviceGray, ColorSpace.DeviceRGB, ColorSpace.DeviceCMYK].map(({ pointer }) => pointer));

// --- [MODELS] --------------------------------------------------------------------------

const Mark = Data.taggedEnum<Mark>();

const Space = Schema.TaggedUnion({
    Device: { model: Schema.Literals(['Gray', 'RGB', 'CMYK']) },
    CIEBased: { model: Schema.Literals(['Gray', 'RGB', 'CMYK', 'Lab']) },
    Indexed: {},
    Separation: {},
    DeviceN: { colorants: Schema.Int },
});

const Subtype = Schema.Literals(['Type1', 'MMType1', 'TrueType', 'Type3', 'CIDFontType0', 'CIDFontType2']);

const OverprintMode = Schema.Literals([0, 1]);

const Boundary = Schema.Literals(Page.BOXES);

class PageFacts extends Schema.Opaque<PageFacts>()(
    Schema.Struct({
        boundaries: Schema.Record(Boundary, Box),
        declared: Schema.ReadonlySet(Boundary),
        rotation: Schema.Literals([0, 90, 180, 270]),
        label: Schema.String,
        annotations: Schema.Array(Schema.Struct({ type: Schema.Literals(PDFAnnotation.ANNOT_TYPES), bounds: Box, contents: Schema.Option(Schema.String), author: Schema.Option(Schema.String) })),
    }),
) {}

class Inventory extends Schema.Class<Inventory, { readonly brand: unique symbol }>('Inventory')({
    ...PageFacts.fields,
    fonts: Schema.Array(Schema.Struct({ resource: Schema.String, baseFont: Schema.Option(Schema.String), subtype: Schema.Option(Subtype), embedded: Schema.Boolean, subset: Schema.Boolean, toUnicode: Schema.Boolean })),
    images: Schema.Array(
        Schema.Struct({
            width: Schema.Int,
            height: Schema.Int,
            bitsPerComponent: Schema.Int,
            components: Schema.Int,
            colorSpace: Schema.Option(Space),
            mask: Schema.Boolean,
            resolution: Schema.Struct({ x: Schema.Finite.check(Schema.isGreaterThan(0)), y: Schema.Finite.check(Schema.isGreaterThan(0)) }),
        }),
    ),
    colorSpaces: Schema.Array(Space),
    spots: Schema.ReadonlySet(Schema.String),
    transparency: Schema.Struct({ softMask: Schema.Boolean, blendModes: Schema.ReadonlySet(Schema.Literals(Device.BLEND_MODES)), alpha: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })) }),
    overprint: Schema.Struct({ fill: Schema.Boolean, stroke: Schema.Boolean, modes: Schema.ReadonlySet(OverprintMode) }),
    strokes: Schema.Array(Schema.Struct({ width: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), bounds: Box })),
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

const members = (dictionary: PDFObject): readonly (readonly [string, PDFObject])[] => {
    const found: (readonly [string, PDFObject])[] = [];
    dictionary.forEach((value, key) => {
        found.push([`${key}`, value]);
    });
    return found;
};

const names = (array: PDFObject): readonly string[] =>
    Array.allocate(array.length)
        .keys()
        .map((index) => array.get(index).asName())
        .toArray();

const box = ([minX, minY, maxX, maxY]: Rect): Box => Box.fromBounds({ minX, minY, maxX, maxY });

const expansion = ([a, b, c, d]: Matrix): number => Math.sqrt(Math.abs(a * d - b * c));

const picture = (image: Image, [a, b, c, d]: Matrix) => ({
    width: image.getWidth(),
    height: image.getHeight(),
    bitsPerComponent: image.getBitsPerComponent(),
    components: image.getNumberOfComponents(),
    resolution: { x: (image.getWidth() * POINTS_PER_INCH) / Math.hypot(a, b), y: (image.getHeight() * POINTS_PER_INCH) / Math.hypot(c, d) },
});

const decodeSpace = (colorSpace: ColorSpace | null): Option.Option<typeof Space.Type> =>
    Option.fromNullishOr(colorSpace).pipe(
        Option.flatMap((painted) =>
            Schema.decodeUnknownOption(Space)(
                Match.value(painted.getType()).pipe(
                    Match.when('Indexed', () => ({ _tag: 'Indexed' })),
                    Match.when('Separation', () => (painted.getNumberOfComponents() === 1 ? { _tag: 'Separation' } : { _tag: 'DeviceN', colorants: painted.getNumberOfComponents() })),
                    Match.orElse((model) => ({ _tag: DEVICE.has(painted.pointer) ? 'Device' : 'CIEBased', model })),
                ),
            ),
        ),
    );

const colorants = (space: PDFObject): readonly string[] =>
    Option.match(
        Option.liftPredicate(space, (held) => held.isArray()),
        {
            onNone: () => [],
            onSome: (array) =>
                Match.value(array.get(0).asName()).pipe(
                    Match.when('Separation', () => [array.get(1).asName()]),
                    Match.when('DeviceN', () => Array.difference(names(array.get(1)), names(array.get(4, 'Process', 'Components')))),
                    Match.when('Indexed', () => colorants(array.get(1))),
                    Match.orElse(() => []),
                ),
        },
    );

const isSpot = Predicate.not(Schema.is(Schema.Literals(['Cyan', 'Magenta', 'Yellow', 'Black', 'All', 'None'])));

const reach = (state: { readonly visited: ReadonlySet<number>; readonly scopes: readonly PDFObject[] }, resources: PDFObject): typeof state =>
    [...members(resources.get('XObject')), ...members(resources.get('Pattern')), ...members(resources.get('Font'))]
        .map(([, owner]) => owner)
        .concat(members(resources.get('ExtGState')).map(([, graphics]) => graphics.get('SMask', 'G')))
        .filter((owner) => !owner.isNull() && !owner.get('Resources').isNull())
        .reduce<typeof state>((held, owner) => (owner.isIndirect() && held.visited.has(owner.asIndirect()) ? held : reach({ visited: new Set([...held.visited, owner.asIndirect()]), scopes: held.scopes }, owner.get('Resources'))), { visited: state.visited, scopes: [...state.scopes, resources] });

const facts = (page: PDFPage) => {
    const [a, b] = page.getTransform();
    return {
        boundaries: Document.boundaries(page),
        declared: new Set(Page.BOXES.filter((boundary) => !page.getObject().getInheritable(boundary).isNull())),
        rotation: ((Math.round((Math.atan2(b, a) * 180) / Math.PI) % 360) + 360) % 360,
        label: page.getLabel(),
        annotations: page.getAnnotations().map((annotation) => ({
            type: annotation.getType(),
            bounds: box(annotation.getBounds()),
            contents: Option.liftPredicate(annotation.getContents(), String.isNonEmpty),
            author: Option.liftPredicate(annotation.getAuthor(), String.isNonEmpty),
        })),
    };
};

const page = Effect.fn('Inspection.page')(function* (document: PDFDocument, index: number) {
    const subject = `page ${index + 1}`;
    const loaded = yield* Document.page(document, index);
    const read = yield* Effect.try({ try: () => facts(loaded), catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf' }, subject) });
    return yield* Schema.decodeUnknownEffect(PageFacts)(read).pipe(Effect.mapError(PdfError.of({ _tag: 'Malformed' }, subject)));
}, Effect.scoped);

const inventory = Effect.fn('Inspection.inventory')(function* (document: PDFDocument, index: number) {
    const subject = `page ${index + 1}`;
    const engine = PdfError.of({ _tag: 'Engine', engine: 'mupdf' }, subject);
    const loaded = yield* Document.page(document, index);
    const read = yield* Effect.try({ try: () => facts(loaded), catch: engine });
    const marks: Mark[] = [];
    const clips: Option.Option<Box>[] = [Option.some(read.boundaries.MediaBox)];
    const tiles: Rect[] = [];
    const masks: Rect[] = [];
    const region = (rect: Rect): Option.Option<Box> =>
        Array.last(clips).pipe(
            Option.flatten,
            Option.flatMap((clip) =>
                Array.last(tiles).pipe(
                    Option.getOrElse(() => rect),
                    Option.liftPredicate(Predicate.not(Rect.isInfinite)),
                    Option.match({
                        onNone: () => Option.some(clip),
                        onSome: (finite) =>
                            Option.liftPredicate(finite, Rect.isValid).pipe(
                                Option.flatMap((valid) => clip.intersect(box(valid))),
                                Option.filter((visible) => !visible.isEmpty),
                            ),
                    }),
                ),
            ),
        );
    const placement = (ctm: Matrix): Option.Option<Box> => Option.liftPredicate(ctm, (placed) => expansion(placed) > 0).pipe(Option.flatMap((placed) => region(Rect.transform(UNIT, placed))));
    const record = (visible: Option.Option<Box>, mark: (bounds: Box) => Mark) => {
        marks.push(
            ...visible.pipe(
                Option.filter(() => Array.isReadonlyArrayEmpty(masks)),
                Option.map(mark),
                Option.toArray,
            ),
        );
    };
    const device = yield* Document.acquire(
        () =>
            new Device({
                fillPath: (path, _evenOdd, ctm, colorSpace, _color, alpha) => record(region(path.getBounds(null, ctm)), (bounds) => Mark.Paint({ bounds, space: decodeSpace(colorSpace), alpha, width: Option.none() })),
                strokePath: (path, state, ctm, colorSpace, _color, alpha) => record(region(path.getBounds(state, ctm)), (bounds) => Mark.Paint({ bounds, space: decodeSpace(colorSpace), alpha, width: Option.some(state.getLineWidth() * expansion(ctm)) })),
                fillText: (text, ctm, colorSpace, _color, alpha) => record(region(text.getBounds(null, ctm)), (bounds) => Mark.Paint({ bounds, space: decodeSpace(colorSpace), alpha, width: Option.none() })),
                strokeText: (text, state, ctm, colorSpace, _color, alpha) => record(region(text.getBounds(state, ctm)), (bounds) => Mark.Paint({ bounds, space: decodeSpace(colorSpace), alpha, width: Option.some(state.getLineWidth() * expansion(ctm)) })),
                fillShade: (shade, ctm, alpha) => record(region(Rect.transform(shade.getBounds(), ctm)), (bounds) => Mark.Paint({ bounds, space: Option.none(), alpha, width: Option.none() })),
                fillImage: (image, ctm, alpha) => record(placement(ctm), (bounds) => Mark.Image({ bounds, alpha, image: { ...picture(image, ctm), colorSpace: decodeSpace(image.getColorSpace()), mask: false } })),
                fillImageMask: (image, ctm, colorSpace, _color, alpha) => record(placement(ctm), (bounds) => Mark.Image({ bounds, alpha, image: { ...picture(image, ctm), colorSpace: decodeSpace(colorSpace), mask: true } })),
                clipPath: (path, _evenOdd, ctm) => {
                    clips.push(region(path.getBounds(null, ctm)));
                },
                clipStrokePath: (path, state, ctm) => {
                    clips.push(region(path.getBounds(state, ctm)));
                },
                clipText: (text, ctm) => {
                    clips.push(region(text.getBounds(null, ctm)));
                },
                clipStrokeText: (text, state, ctm) => {
                    clips.push(region(text.getBounds(state, ctm)));
                },
                clipImageMask: (_image, ctm) => {
                    clips.push(placement(ctm));
                },
                popClip: () => {
                    clips.pop();
                },
                beginMask: (area) => {
                    record(region(area), (bounds) => Mark.Mask({ bounds }));
                    masks.push(area);
                },
                endMask: () => {
                    masks.pop();
                    clips.push(Array.last(clips).pipe(Option.flatten));
                },
                beginGroup: (area, _colorSpace, _isolated, _knockout, blend, alpha) => record(region(area), (bounds) => Mark.Group({ bounds, blend, alpha })),
                beginTile: (area) => {
                    tiles.push(area);
                    return 0;
                },
                endTile: () => {
                    tiles.pop();
                },
            }),
        `${subject} contents`,
    );
    yield* Effect.try({
        try: () => {
            loaded.runPageContents(device, Matrix.identity);
            device.close();
        },
        catch: engine,
    });
    const resources = yield* Effect.try({
        try: () => {
            const { scopes } = reach({ visited: new Set(), scopes: [] }, loaded.getObject().getInheritable('Resources'));
            const states = scopes
                .flatMap((scope) => members(scope.get('ExtGState')))
                .map(([, graphics]) => ({
                    stroke: graphics.get('OP').asBoolean(),
                    fill: Option.liftPredicate(graphics.get('op'), (op) => !op.isNull())
                        .pipe(Option.getOrElse(() => graphics.get('OP')))
                        .asBoolean(),
                    mode: Schema.decodeUnknownOption(OverprintMode)(graphics.get('OPM').valueOf()),
                }));
            return {
                fonts: Array.dedupe(
                    scopes
                        .flatMap((scope) => members(scope.get('Font')))
                        .map(([resource, font]) =>
                            Option.liftPredicate(font.get('DescendantFonts', 0), (descendant) => !descendant.isNull()).pipe(
                                Option.getOrElse(() => font),
                                (program) => ({
                                    resource,
                                    baseFont: Option.liftPredicate(font.get('BaseFont').asName(), String.isNonEmpty),
                                    subtype: Schema.decodeUnknownOption(Subtype)(program.get('Subtype').asName()),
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
                            ...members(scope.get('ColorSpace')).map(([, space]) => space),
                            ...members(scope.get('XObject')).map(([, xobject]) => xobject.get('ColorSpace')),
                            ...members(scope.get('Shading')).map(([, shading]) => shading.get('ColorSpace')),
                            ...members(scope.get('Pattern')).map(([, pattern]) => pattern.get('Shading', 'ColorSpace')),
                        ])
                        .flatMap(colorants)
                        .filter(isSpot),
                ),
                overprint: {
                    fill: states.some(({ fill }) => fill),
                    stroke: states.some(({ stroke }) => stroke),
                    modes: new Set(states.filter(({ fill, stroke }) => fill || stroke).flatMap(({ mode }) => Option.toArray(mode))),
                },
            };
        },
        catch: engine,
    });
    const paints = Array.filterMap(marks, Filter.tagged('Paint'));
    const placed = Array.filterMap(marks, Filter.tagged('Image'));
    const groups = Array.filterMap(marks, Filter.tagged('Group'));
    return yield* Schema.decodeUnknownEffect(Inventory)({
        ...read,
        ...resources,
        images: placed.map(({ image }) => image),
        colorSpaces: Array.dedupe(Array.getSomes([...paints.map(({ space }) => space), ...placed.map(({ image }) => image.colorSpace)])),
        transparency: {
            softMask: marks.some(Mark.$is('Mask')),
            blendModes: new Set(groups.map(({ blend }) => blend).filter((blend) => blend !== Device.BLEND_NORMAL)),
            alpha: Array.min([1, ...[...paints, ...placed, ...groups].map(({ alpha }) => alpha)], Order.Number),
        },
        strokes: paints.flatMap(({ width, bounds }) =>
            width.pipe(
                Option.map((points) => ({ width: points, bounds })),
                Option.toArray,
            ),
        ),
        painted: Box.unionAll([...paints, ...placed].map(({ bounds }) => bounds)),
    }).pipe(Effect.mapError(PdfError.of({ _tag: 'Malformed' }, subject)));
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Inspection = {
    Space,
    PageFacts,
    Inventory,
    page,
    inventory,
    document: (document: PDFDocument): Effect.Effect<readonly Inventory[], PdfError> => Effect.forEach(Document.indices(document), (index) => inventory(document, index)).pipe(Effect.catchTag('NoSuchElementError', Effect.die)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Inspection };
