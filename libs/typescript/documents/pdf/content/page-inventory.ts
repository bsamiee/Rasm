import { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Array, Chunk, Data, Effect, Filter, HashSet, Match, MutableRef, Option, Order, Schema, String, Struct } from 'effect';
import type { BlendMode, ColorSpace, Image, Matrix, PDFAnnotationType, PDFDocument, PDFObject, PDFPage, Rect } from 'mupdf';
import type { Mupdf } from '#/engines/mupdf';
import { PdfError } from '#/errors';
import { PdfObject } from '#/object';
import { Page } from '#/page';

// --- [VALUES] --------------------------------------------------------------------------

const SUBSET = /^[A-Z]{6}\+/v;
const POINTS_PER_INCH = Length.of(1, 'in').to('pt');
const MEDIA = { DCTDecode: 'image/jpeg', JPXDecode: 'image/jp2' } as const;
const PROCESS: ReadonlySet<string> = new Set(['Cyan', 'Magenta', 'Yellow', 'Black', 'All', 'None']);
const BLENDS = { Normal: true, Multiply: true, Screen: true, Overlay: true, Darken: true, Lighten: true, ColorDodge: true, ColorBurn: true, HardLight: true, SoftLight: true, Difference: true, Exclusion: true, Hue: true, Saturation: true, Color: true, Luminosity: true } as const satisfies Record<BlendMode, true>;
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

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'mupdf' {
    interface Path {
        getBounds(strokeState: null, transform: Matrix): Rect;
    }
    interface Text {
        getBounds(strokeState: null, transform: Matrix): Rect;
    }
}

type Library = Mupdf['library'];
type Own = Parameters<Parameters<Page['use']>[0]>[3];

type Mark = Data.TaggedEnum<{
    Paint: { readonly bounds: Box; readonly alpha: number; readonly space: ColorSpace | null; readonly width: Option.Option<number> };
    Image: { readonly bounds: Box; readonly alpha: number; readonly space: ColorSpace | null; readonly pointer: number; readonly attributes: ReturnType<typeof readImageAttributes>; readonly resolution: { readonly x: number; readonly y: number } };
    Group: typeof Group.Type & { readonly bounds: Box; readonly alpha: number };
    Mask: { readonly bounds: Box };
}>;

const Mark = Data.taggedEnum<Mark>();

const FontSubtype = Schema.Literals(['Type1', 'MMType1', 'TrueType', 'Type3', 'CIDFontType0', 'CIDFontType2']);

const OverprintMode = Schema.Literals([0, 1]);

const ColorSpaceFamily = Schema.TaggedUnion({ Device: { model: Schema.Literals(['Gray', 'RGB', 'CMYK']) }, CIEBased: { model: Schema.Literals(['Gray', 'RGB', 'CMYK', 'Lab']) }, Indexed: {}, Separation: {}, DeviceN: { colorants: Schema.Int } });

const Group = Schema.Struct({ isolated: Schema.Boolean, knockout: Schema.Boolean, blend: Schema.Literals(Struct.keys(BLENDS)) });

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const Placement = Schema.Struct({
    width: Schema.Int,
    height: Schema.Int,
    bitsPerComponent: Schema.Int,
    components: Schema.Int,
    mask: Schema.Boolean,
    colorSpace: Schema.Option(ColorSpaceFamily),
    bounds: Box,
    resolution: Schema.Struct({ x: Positive, y: Positive }),
    source: Schema.Option(Schema.Struct({ object: Schema.Int, resource: Schema.String, filters: Schema.Array(Schema.Literals(['ASCIIHexDecode', 'ASCII85Decode', 'LZWDecode', 'FlateDecode', 'BrotliDecode', 'RunLengthDecode', 'CCITTFaxDecode', 'JBIG2Decode', 'DCTDecode', 'JPXDecode', 'Crypt'])) })),
});

class PageInventory extends Schema.Class<PageInventory, { readonly brand: unique symbol }>('PageInventory')({
    boundaries: Schema.Record(Page.Boundary, Box),
    declaredBoundaries: Schema.ReadonlySet(Page.Boundary),
    rotation: Page.Rotation,
    label: Schema.String,
    annotations: Schema.Array(Schema.Struct({ type: Schema.Literals(Struct.keys(ANNOTATIONS)), bounds: Box, contents: Schema.Option(Schema.String), author: Schema.Option(Schema.String) })),
    fonts: Schema.Array(Schema.Struct({ resource: Schema.String, baseFont: Schema.Option(Schema.String), subtype: Schema.Option(FontSubtype), embedded: Schema.Boolean, subset: Schema.Boolean, toUnicode: Schema.Boolean })),
    images: Schema.Array(Placement),
    colorSpaces: Schema.Array(ColorSpaceFamily),
    spotColorants: Schema.ReadonlySet(Schema.String),
    transparency: Schema.Struct({ softMask: Schema.Boolean, blendModes: Schema.ReadonlySet(Group.fields.blend), alpha: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), groups: Schema.Array(Group) }),
    overprint: Schema.Struct({ fill: Schema.Boolean, stroke: Schema.Boolean, modes: Schema.ReadonlySet(OverprintMode) }),
    strokes: Schema.Array(Schema.Struct({ width: Box.Extent, bounds: Box })),
    paintedBounds: Schema.Option(Box),
}) {
    static readonly ColorSpaceFamily = ColorSpaceFamily;

    static readonly of = Effect.fn('PageInventory.of')((page: Page) =>
        page
            .use((loaded, pdf, library, own) => {
                const marks = collectMarks(loaded, library, own);
                const paints = Array.filterMap(marks, Filter.tagged('Paint'));
                const placements = Array.filterMap(marks, Filter.tagged('Image'));
                const groups = Array.filterMap(marks, Filter.tagged('Group'));
                const { sources, ...resources } = readResources(loaded, pdf, own);
                const visibleMarks = [...paints, ...placements];
                const { boundaries, declaredBoundaries, rotation, label } = page;
                return {
                    boundaries,
                    declaredBoundaries,
                    rotation,
                    label,
                    ...resources,
                    annotations: loaded.getAnnotations().map((annotation) => ({ type: annotation.getType(), bounds: Box.fromTuple(annotation.getBounds()), contents: nonEmptyText(annotation.getContents()), author: nonEmptyText(annotation.getAuthor()) })),
                    images: placements.map(({ bounds, space, pointer, attributes, resolution }) => ({ ...attributes, bounds, resolution, colorSpace: family(space, library), source: Option.fromUndefinedOr(sources.get(pointer)) })),
                    colorSpaces: Array.dedupe(Array.getSomes(visibleMarks.map(({ space }) => family(space, library)))),
                    transparency: {
                        softMask: marks.some(Mark.$is('Mask')),
                        blendModes: new Set(groups.map(Struct.get('blend')).filter((blend) => blend !== library.Device.BLEND_NORMAL)),
                        alpha: [...visibleMarks, ...groups].reduce((lowest, { alpha }) => Math.min(lowest, alpha), 1),
                        groups: Array.dedupe(groups.map(Struct.pick(Struct.keys(Group.fields)))),
                    },
                    strokes: paints.flatMap(({ width, bounds }) => Option.toArray(width).map((points) => ({ width: points, bounds }))),
                    paintedBounds: Box.unionAll(visibleMarks.map(Struct.get('bounds'))),
                };
            })
            .pipe(Effect.flatMap((attributes) => Effect.mapError(decodeInventory(attributes), PdfError.from({ _tag: 'Malformed' }, `page ${page.index + 1}`)))),
    );

    static readonly original = Effect.fn('PageInventory.original')((page: Page, { source }: Pick<typeof Placement.Type, 'source'>) =>
        page.use((_page, pdf, _library, own) =>
            Option.flatMap(source, ({ object, filters }) =>
                Option.map(
                    Option.liftPredicate(filters, (chain): chain is readonly [keyof typeof MEDIA] => chain.length === 1 && Object.hasOwn(MEDIA, chain[0] ?? '')),
                    ([filter]) => ({ mime: MEDIA[filter], bytes: own(pdf.newIndirect(object).readRawStream()).asUint8Array().slice() }),
                ),
            ),
        ),
    );

    hairlines(width: number): PageInventory['strokes'] {
        return this.strokes.filter((stroke) => stroke.width < width);
    }

    get thinnest(): Option.Option<PageInventory['strokes'][number]> {
        return Option.map(Option.liftPredicate(this.strokes, Array.isReadonlyArrayNonEmpty), (strokes) => Array.min(strokes, Order.mapInput(Order.Number, Struct.get('width'))));
    }

    get hasTransparency(): boolean {
        return this.transparency.softMask || this.transparency.blendModes.size > 0 || this.transparency.alpha < 1;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInventory = Schema.decodeUnknownEffect(PageInventory);
const decodeFontSubtype = Schema.decodeUnknownOption(FontSubtype);
const decodeOverprintMode = Schema.decodeUnknownOption(OverprintMode);

const nonEmptyText = Option.liftPredicate(String.isNonEmpty);

const expansion = ([a, b, c, d]: Matrix): number => Math.sqrt(Math.abs(a * d - b * c));

const readImageAttributes = (image: Image) => ({ width: image.getWidth(), height: image.getHeight(), bitsPerComponent: image.getBitsPerComponent(), components: image.getNumberOfComponents(), mask: image.getImageMask() });

const family = (space: ColorSpace | null, { ColorSpace: spaces }: Library) =>
    Option.map(Option.fromNullOr(space), (painting) => {
        const components = painting.getNumberOfComponents();
        const isDevice = [spaces.DeviceGray, spaces.DeviceRGB, spaces.DeviceCMYK].some(({ pointer }) => pointer === painting.pointer);
        return Match.value(painting.getType()).pipe(
            Match.withReturnType<{ readonly _tag: string; readonly model?: string; readonly colorants?: number }>(),
            Match.when('Indexed', (_tag) => ({ _tag })),
            Match.when('Separation', (_tag) => (components === 1 ? { _tag } : { _tag: 'DeviceN', colorants: components })),
            Match.orElse((model) => ({ _tag: isDevice ? 'Device' : 'CIEBased', model })),
        );
    });

// --- [PAINTING]

const collectMarks = (page: PDFPage, { Device, Matrix: matrices, Rect: rects }: Library, own: Own): readonly Mark[] => {
    const deviceState = MutableRef.make({ clips: [Option.some(Box.fromTuple(page.getBounds('MediaBox')))], tiles: Array.empty<Rect>(), masks: 0, marks: Chunk.empty<Mark>() });
    const change = (update: (state: (typeof deviceState)['current']) => Partial<(typeof deviceState)['current']>): void => {
        MutableRef.update(deviceState, (state) => ({ ...state, ...update(state) }));
    };
    const region = (rect: Rect): Option.Option<Box> => {
        const { clips, tiles } = MutableRef.get(deviceState);
        const area = tiles.at(-1) ?? rect;
        return Array.last(clips).pipe(
            Option.flatten,
            Option.flatMap((clip) =>
                rects.isInfinite(area)
                    ? Option.some(clip)
                    : Option.liftPredicate(area, rects.isValid).pipe(
                          Option.flatMap((valid) => clip.intersect(Box.fromTuple(valid))),
                          Option.filter(({ isEmpty }) => !isEmpty),
                      ),
            ),
        );
    };
    const placement = (ctm: Matrix): Option.Option<Box> => (expansion(ctm) > 0 ? region(rects.transform([0, 0, 1, 1], ctm)) : Option.none());
    const record = (visible: Option.Option<Box>, mark: (bounds: Box) => Mark): void =>
        Option.toArray(visible)
            .filter(() => MutableRef.get(deviceState).masks === 0)
            .forEach((bounds) => change(({ marks }) => ({ marks: Chunk.append(marks, mark(bounds)) })));
    const clip = (visible: Option.Option<Box>): void => change(({ clips }) => ({ clips: [...clips, visible] }));
    const paint = (rect: Rect, space: ColorSpace | null, alpha: number, width = Option.none<number>()): void => record(region(rect), (bounds) => Mark.Paint({ bounds, space, alpha, width }));
    const place = (image: Image, space: ColorSpace | null, ctm: Matrix, alpha: number): void => {
        const attributes = readImageAttributes(image);
        record(placement(ctm), (bounds) => Mark.Image({ bounds, alpha, space, attributes, pointer: Number(image.pointer), resolution: { x: (attributes.width * POINTS_PER_INCH) / Math.hypot(ctm[0], ctm[1]), y: (attributes.height * POINTS_PER_INCH) / Math.hypot(ctm[2], ctm[3]) } }));
    };
    const device = own(
        new Device({
            fillPath: (path, _evenOdd, ctm, space, _color, alpha) => paint(path.getBounds(null, ctm), space, alpha),
            strokePath: (path, state, ctm, space, _color, alpha) => paint(path.getBounds(state, ctm), space, alpha, Option.some(state.getLineWidth() * expansion(ctm))),
            fillText: (text, ctm, space, _color, alpha) => paint(text.getBounds(null, ctm), space, alpha),
            strokeText: (text, state, ctm, space, _color, alpha) => paint(text.getBounds(state, ctm), space, alpha, Option.some(state.getLineWidth() * expansion(ctm))),
            fillShade: (shade, ctm, alpha) => paint(rects.transform(shade.getBounds(), ctm), null, alpha),
            fillImage: (image, ctm, alpha) => place(image, image.getColorSpace(), ctm, alpha),
            fillImageMask: (image, ctm, space, _color, alpha) => place(image, space, ctm, alpha),
            clipPath: (path, _evenOdd, ctm) => clip(region(path.getBounds(null, ctm))),
            clipStrokePath: (path, state, ctm) => clip(region(path.getBounds(state, ctm))),
            clipText: (text, ctm) => clip(region(text.getBounds(null, ctm))),
            clipStrokeText: (text, state, ctm) => clip(region(text.getBounds(state, ctm))),
            clipImageMask: (_image, ctm) => clip(placement(ctm)),
            popClip: () => change(({ clips }) => ({ clips: clips.slice(0, -1) })),
            beginMask: (area) => {
                record(region(area), (bounds) => Mark.Mask({ bounds }));
                change(({ masks }) => ({ masks: masks + 1 }));
            },
            endMask: () => change(({ masks, clips }) => ({ masks: masks - 1, clips: [...clips, Option.flatten(Array.last(clips))] })),
            beginGroup: (area, _space, isolated, knockout, blend, alpha) => record(region(area), (bounds) => Mark.Group({ bounds, isolated, knockout, blend, alpha })),
            beginTile: (area) => {
                change(({ tiles }) => ({ tiles: [...tiles, area] }));
                return 0;
            },
            endTile: () => change(({ tiles }) => ({ tiles: tiles.slice(0, -1) })),
        }),
    );
    page.runPageContents(device, matrices.identity);
    device.close();
    return Chunk.toReadonlyArray(MutableRef.get(deviceState).marks);
};

// --- [RESOURCES]

const scopes = (visited: HashSet.HashSet<number>, resources: PDFObject): readonly [HashSet.HashSet<number>, readonly PDFObject[]] => {
    const owners = [...['XObject', 'Pattern', 'Font'].flatMap((category) => PdfObject.entries(resources.get(category)).map(([, owner]) => owner)), ...PdfObject.entries(resources.get('ExtGState')).map(([, state]) => state.get('SMask', 'G'))].filter((owner) => !owner.isNull() && !owner.get('Resources').isNull());
    const [reached, nested] = Array.mapAccum(owners, visited, (visitedNumbers, owner) => {
        const number = owner.asIndirect();
        return number > 0 && HashSet.has(visitedNumbers, number) ? ([visitedNumbers, []] as const) : scopes(number > 0 ? HashSet.add(visitedNumbers, number) : visitedNumbers, owner.get('Resources'));
    });
    return [reached, [resources, ...nested.flat()]];
};

const colorants = (space: PDFObject): readonly string[] =>
    Match.value(space.isArray() ? space.get(0).asName() : '').pipe(
        Match.withReturnType<readonly string[]>(),
        Match.when('Separation', () => [space.get(1).asName()]),
        Match.when('DeviceN', () => Array.difference(PdfObject.names(space.get(1)), PdfObject.names(space.get(4, 'Process', 'Components')))),
        Match.when('Indexed', () => colorants(space.get(1))),
        Match.orElse(() => []),
    );

const readResources = (page: PDFPage, pdf: PDFDocument, own: Own) => {
    const reached = Option.toArray(PdfObject.present(page.getObject().getInheritable('Resources'))).flatMap((resources) => scopes(HashSet.empty(), resources)[1]);
    const entries = (category: string) => reached.flatMap((scope) => PdfObject.entries(scope.get(category)));
    const states = entries('ExtGState').map(([, state]) => {
        const stroke = state.get('OP');
        const fill = PdfObject.present(state.get('op')).pipe(Option.getOrElse(() => stroke));
        return { stroke: stroke.asBoolean(), fill: fill.asBoolean(), mode: Option.flatMap(PdfObject.present(state.get('OPM')), (mode) => decodeOverprintMode(mode.valueOf())) };
    });
    const images = entries('XObject').filter(([, object]) => object.isStream() && object.get('Subtype').asName() === 'Image');
    return {
        fonts: Array.dedupe(
            entries('Font').map(([resource, font]) => {
                const program = PdfObject.present(font.get('DescendantFonts', 0)).pipe(Option.getOrElse(() => font));
                const baseFont = font.get('BaseFont').asName();
                return {
                    resource,
                    baseFont: nonEmptyText(baseFont),
                    subtype: decodeFontSubtype(program.get('Subtype').asName()),
                    embedded: [['CharProcs'], ['FontDescriptor', 'FontFile'], ['FontDescriptor', 'FontFile2'], ['FontDescriptor', 'FontFile3']].some((path) => !program.get(...path).isNull()),
                    subset: SUBSET.test(baseFont),
                    toUnicode: !font.get('ToUnicode').isNull(),
                };
            }),
        ),
        spotColorants: new Set([...entries('ColorSpace').map(([, space]) => space), ...[...entries('XObject'), ...entries('Shading')].map(([, owner]) => owner.get('ColorSpace')), ...entries('Pattern').map(([, pattern]) => pattern.get('Shading', 'ColorSpace'))].flatMap(colorants).filter((name) => !PROCESS.has(name))),
        overprint: { fill: states.some(Struct.get('fill')), stroke: states.some(Struct.get('stroke')), modes: new Set(states.flatMap(({ fill, stroke, mode }) => (fill || stroke ? Option.toArray(mode) : []))) },
        sources: new Map(images.map(([resource, object]) => [Number(own(pdf.loadImage(object)).pointer), { object: object.asIndirect(), resource, filters: PdfObject.items(object.get('Filter')).map((filter) => filter.asName()) }])),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PageInventory };
