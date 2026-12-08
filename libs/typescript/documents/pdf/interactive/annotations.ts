import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, DateTime, Effect, Number, Option, pipe, Predicate, Record, Schema, String, Struct } from 'effect';
import type { AnnotColor, ColorSpace, PDFAnnotation, PDFAnnotationBorderEffect, PDFAnnotationBorderStyle, PDFAnnotationIntent, PDFAnnotationLineEndingStyle, PDFAnnotationType, PDFDocument, PDFObject, PDFPage, Quad as Corners, Rect } from 'mupdf';
import { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Mupdf = Effect.Success<typeof Document.mupdf>;

interface Access<A> {
    read(annotation: PDFAnnotation, engine: Mupdf): Option.Option<A>;
    write(annotation: PDFAnnotation, value: A, engine: Mupdf): void;
}

interface Optional extends Struct.Lambda {
    <const Row extends { readonly schema: Schema.Top }>(row: Row): Schema.optionalKey<Row['schema']>;
    readonly '~lambda.out': this['~lambda.in'] extends { readonly schema: infer S extends Schema.Top } ? Schema.optionalKey<S> : never;
}

type Values = { readonly [K in keyof typeof FIELDS]: (typeof FIELDS)[K]['schema']['Type'] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'mupdf' } as const;
const ENDINGS = { None: true, Square: true, Circle: true, Diamond: true, OpenArrow: true, ClosedArrow: true, Butt: true, ROpenArrow: true, RClosedArrow: true, Slash: true } as const satisfies Record<PDFAnnotationLineEndingStyle, true>;
const BORDERS = { Solid: true, Dashed: true, Beveled: true, Inset: true, Underline: true } as const satisfies Record<PDFAnnotationBorderStyle, true>;
const EFFECTS = { None: true, Cloudy: true } as const satisfies Record<PDFAnnotationBorderEffect, true>;
const INTENTS = {
    FreeTextCallout: { subtype: 'FreeText', engine: 'FreeTextCallout' },
    FreeTextTypeWriter: { subtype: 'FreeText', engine: 'FreeTextTypeWriter' },
    LineArrow: { subtype: 'Line', engine: 'LineArrow' },
    LineDimension: { subtype: 'Line', engine: 'LineDimension' },
    PolygonCloud: { subtype: 'Polygon', engine: 'PolygonCloud' },
    PolygonDimension: { subtype: 'Polygon', engine: 'PolygonDimension' },
    PolyLineDimension: { subtype: 'PolyLine', engine: 'PloyLine' },
    StampImage: { subtype: 'Stamp', engine: 'StampImage' },
    StampSnapshot: { subtype: 'Stamp', engine: 'StampSnapshot' },
} as const satisfies Record<string, { readonly subtype: PDFAnnotationType; readonly engine: NonNullable<PDFAnnotationIntent> }>;
const FLAGS = {
    Invisible: ({ IS_INVISIBLE }) => IS_INVISIBLE,
    Hidden: ({ IS_HIDDEN }) => IS_HIDDEN,
    Print: ({ IS_PRINT }) => IS_PRINT,
    NoZoom: ({ IS_NO_ZOOM }) => IS_NO_ZOOM,
    NoRotate: ({ IS_NO_ROTATE }) => IS_NO_ROTATE,
    NoView: ({ IS_NO_VIEW }) => IS_NO_VIEW,
    ReadOnly: ({ IS_READ_ONLY }) => IS_READ_ONLY,
    Locked: ({ IS_LOCKED }) => IS_LOCKED,
    ToggleNoView: ({ IS_TOGGLE_NO_VIEW }) => IS_TOGGLE_NO_VIEW,
    LockedContents: ({ IS_LOCKED_CONTENTS }) => IS_LOCKED_CONTENTS,
} satisfies Record<string, (statics: typeof PDFAnnotation) => number>;
const JUSTIFICATION = { Left: 0, Center: 1, Right: 2 } as const;
const IMAGES = {
    None: ({ REDACT_IMAGE_NONE }) => REDACT_IMAGE_NONE,
    Remove: ({ REDACT_IMAGE_REMOVE }) => REDACT_IMAGE_REMOVE,
    Pixels: ({ REDACT_IMAGE_PIXELS }) => REDACT_IMAGE_PIXELS,
    UnlessInvisible: ({ REDACT_IMAGE_UNLESS_INVISIBLE }) => REDACT_IMAGE_UNLESS_INVISIBLE,
} satisfies Record<string, (statics: typeof PDFPage) => number>;
const LINE_ART = {
    None: ({ REDACT_LINE_ART_NONE }) => REDACT_LINE_ART_NONE,
    Covered: ({ REDACT_LINE_ART_REMOVE_IF_COVERED }) => REDACT_LINE_ART_REMOVE_IF_COVERED,
    Touched: ({ REDACT_LINE_ART_REMOVE_IF_TOUCHED }) => REDACT_LINE_ART_REMOVE_IF_TOUCHED,
} satisfies Record<string, (statics: typeof PDFPage) => number>;
const TEXT = {
    Remove: ({ REDACT_TEXT_REMOVE }) => REDACT_TEXT_REMOVE,
    None: ({ REDACT_TEXT_NONE }) => REDACT_TEXT_NONE,
} satisfies Record<string, (statics: typeof PDFPage) => number>;
const SPACES = {
    1: ({ DeviceGray }) => DeviceGray,
    3: ({ DeviceRGB }) => DeviceRGB,
    4: ({ DeviceCMYK }) => DeviceCMYK,
} satisfies Record<(typeof Color.Type)['length'], (spaces: typeof ColorSpace) => ColorSpace>;

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

const Length = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

const Color = Schema.Union([Schema.Tuple([Unit]), Schema.Tuple([Unit, Unit, Unit]), Schema.Tuple([Unit, Unit, Unit, Unit])]);

const Ending = Schema.Literals(Struct.keys(ENDINGS));

const CalloutLine = Schema.Union([Schema.Tuple([Point, Point]), Schema.Tuple([Point, Point, Point])]);

const Content = Schema.TaggedUnion({
    Image: { bytes: Schema.Uint8Array },
    Text: { text: Schema.NonEmptyString, font: Schema.NonEmptyString, size: Schema.Finite.check(Schema.isGreaterThan(0)), program: Schema.optionalKey(Schema.Uint8Array), color: Schema.optionalKey(Color) },
});

class Stamping extends Schema.Opaque<Stamping>()(Schema.Struct({ content: Content, placement: Box.check(Schema.makeFilter((placement: Box) => !placement.isEmpty)), opacity: Schema.optionalKey(Unit) })) {}

// --- [CODECS] --------------------------------------------------------------------------

const box = ([minX, minY, maxX, maxY]: Rect): Box => Box.fromBounds({ minX, minY, maxX, maxY });

const rect = ({ minX, minY, maxX, maxY }: Box): Rect => [minX, minY, maxX, maxY];

const corners = ({ upperLeft, upperRight, lowerLeft, lowerRight }: Quad): Corners => [...Point.toTuple(upperLeft), ...Point.toTuple(upperRight), ...Point.toTuple(lowerLeft), ...Point.toTuple(lowerRight)];

const text = (value: string | null): Option.Option<string> => Option.filter(Option.fromNullOr(value), String.isNonEmpty);

const color = (value: AnnotColor): Option.Option<typeof Color.Type> => Option.liftPredicate(value, Schema.is(Color));

const dated = (annotation: PDFAnnotation, key: 'CreationDate' | 'M', date: () => Date): Option.Option<DateTime.Utc> => (annotation.getObject().get(key).isNull() ? Option.none() : Option.some(DateTime.fromDateUnsafe(date())));

const field = <S extends Schema.Top>(schema: S, access: Access<S['Type']>) => ({ schema, ...access });

const FIELDS = {
    rect: field(Box, { read: (annotation) => Option.some(box(annotation.getRect())), write: (annotation, value) => annotation.setRect(rect(value)) }),
    line: field(Schema.Tuple([Point, Point]), {
        read: (annotation) => pipe(annotation.getLine().map(Point.fromTuple), Option.liftPredicate(Predicate.isTupleOf(2))),
        write: (annotation, [start, end]) => annotation.setLine(Point.toTuple(start), Point.toTuple(end)),
    }),
    vertices: field(Schema.Array(Point), { read: (annotation) => Option.some(annotation.getVertices().map(Point.fromTuple)), write: (annotation, value) => annotation.setVertices(value.map(Point.toTuple)) }),
    ink: field(Point.pipe(Schema.Array, Schema.Array), {
        read: (annotation) => Option.some(annotation.getInkList().map((stroke) => stroke.map(Point.fromTuple))),
        write: (annotation, value) => annotation.setInkList(value.map((stroke) => stroke.map(Point.toTuple))),
    }),
    quads: field(Schema.Array(Quad), {
        read: (annotation) => Option.some(annotation.getQuadPoints().map(([ulx, uly, urx, ury, llx, lly, lrx, lry]) => Quad.make({ upperLeft: Point.of(ulx, uly), upperRight: Point.of(urx, ury), lowerLeft: Point.of(llx, lly), lowerRight: Point.of(lrx, lry) }))),
        write: (annotation, value) => annotation.setQuadPoints(value.map(corners)),
    }),
    contents: field(Schema.String, { read: (annotation) => text(annotation.getContents()), write: (annotation, value) => annotation.setContents(value) }),
    richContents: field(Schema.String, { read: (annotation) => text(annotation.getRichContents()), write: (annotation, value) => annotation.setRichContents(annotation.getContents(), value) }),
    richDefaults: field(Schema.String, { read: (annotation) => text(annotation.getRichDefaults()), write: (annotation, value) => annotation.setRichDefaults(value) }),
    name: field(Schema.String, { read: (annotation) => text(annotation.getName()), write: (annotation, value) => annotation.setName(value) }),
    author: field(Schema.String, { read: (annotation) => text(annotation.getAuthor()), write: (annotation, value) => annotation.setAuthor(value) }),
    subject: field(Schema.String, { read: (annotation) => text(annotation.getSubject()), write: (annotation, value) => annotation.setSubject(value) }),
    language: field(Schema.String, { read: (annotation) => text(annotation.getLanguage()), write: (annotation, value) => annotation.setLanguage(value) }),
    created: field(Schema.DateTimeUtc, { read: (annotation) => dated(annotation, 'CreationDate', () => annotation.getCreationDate()), write: (annotation, value) => annotation.setCreationDate(DateTime.toDateUtc(value)) }),
    flags: field(Schema.ReadonlySet(Schema.Literals(Struct.keys(FLAGS))), {
        read: (annotation, { PDFAnnotation: statics }) => Option.some(new Set(Struct.keys(FLAGS).filter((flag) => (annotation.getFlags() & FLAGS[flag](statics)) !== 0))),
        write: (annotation, value, { PDFAnnotation: statics }) => annotation.setFlags(Number.sumAll(Array.map(Array.fromIterable(value), (flag) => FLAGS[flag](statics)))),
    }),
    color: field(Color, { read: (annotation) => color(annotation.getColor()), write: (annotation, value) => annotation.setColor([...value]) }),
    interior: field(Color, { read: (annotation) => color(annotation.getInteriorColor()), write: (annotation, value) => annotation.setInteriorColor([...value]) }),
    opacity: field(Unit, { read: (annotation) => Option.some(annotation.getOpacity()), write: (annotation, value) => annotation.setOpacity(value) }),
    popup: field(Box, {
        read: (annotation) => (annotation.getObject().get('Popup').isNull() ? Option.none() : Option.some(box(annotation.getPopup()))),
        write: (annotation, value) => annotation.setPopup(rect(value)),
    }),
    open: field(Schema.Boolean, { read: (annotation) => Option.some(annotation.getIsOpen()), write: (annotation, value) => annotation.setIsOpen(value) }),
    icon: field(Schema.NonEmptyString, { read: (annotation) => text(annotation.getIcon()), write: (annotation, value) => annotation.setIcon(value) }),
    intent: field(Schema.Literals(Struct.keys(INTENTS)), {
        read: (annotation) =>
            pipe(
                Option.fromNullOr(annotation.getIntent()),
                Option.flatMap((spelled) => Record.findFirst(INTENTS, ({ engine }) => engine === spelled)),
                Option.map(([intent]) => intent),
            ),
        write: (annotation, value) => annotation.setIntent(INTENTS[value].engine),
    }),
    endings: field(Schema.Struct({ start: Ending, end: Ending }), { read: (annotation) => Option.some(annotation.getLineEndingStyles()), write: (annotation, { start, end }) => annotation.setLineEndingStyles(start, end) }),
    border: field(Schema.Struct({ width: Length, style: Schema.Literals(Struct.keys(BORDERS)), dashes: Schema.Array(Length) }), {
        read: (annotation) =>
            Option.some({
                width: annotation.getBorderWidth(),
                style: annotation.getBorderStyle(),
                dashes: Array.allocate(annotation.getBorderDashCount())
                    .keys()
                    .map((index) => annotation.getBorderDashItem(index))
                    .toArray(),
            }),
        write: (annotation, { width, style, dashes }) => {
            annotation.setBorderWidth(width);
            annotation.setBorderStyle(style);
            annotation.setBorderDashPattern([...dashes]);
        },
    }),
    effect: field(Schema.Struct({ style: Schema.Literals(Struct.keys(EFFECTS)), intensity: Length }), {
        read: (annotation) => Option.some({ style: annotation.getBorderEffect(), intensity: annotation.getBorderEffectIntensity() }),
        write: (annotation, { style, intensity }) => {
            annotation.setBorderEffect(style);
            annotation.setBorderEffectIntensity(intensity);
        },
    }),
    appearance: field(Schema.Struct({ font: Schema.NonEmptyString, size: Length, color: Schema.optionalKey(Color) }), {
        read: (annotation) => {
            const { font, size, color: spelled } = annotation.getDefaultAppearance();
            return Option.some({
                font,
                size,
                ...color(spelled).pipe(
                    Option.map((value) => ({ color: value })),
                    Option.getOrUndefined,
                ),
            });
        },
        write: (annotation, { font, size, color: value }) => annotation.setDefaultAppearance(font, size, value === undefined ? [] : [...value]),
    }),
    justification: field(Schema.Literals(Struct.keys(JUSTIFICATION)), {
        read: (annotation) =>
            Option.map(
                Record.findFirst(JUSTIFICATION, (code) => code === annotation.getQuadding()),
                ([justification]) => justification,
            ),
        write: (annotation, value) => annotation.setQuadding(JUSTIFICATION[value]),
    }),
    callout: field(Schema.Struct({ line: CalloutLine, style: Ending }), {
        read: (annotation) =>
            pipe(
                Option.fromNullOr(annotation.getCalloutLine()),
                Option.filter(() => !annotation.getObject().get('CL').isNull()),
                Option.map((line) => line.map(Point.fromTuple)),
                Option.filter(Schema.is(CalloutLine)),
                Option.map((line) => ({ line, style: annotation.getCalloutStyle() })),
            ),
        write: (annotation, { line, style }) => {
            annotation.setCalloutLine(line.map(Point.toTuple));
            annotation.setCalloutStyle(style);
        },
    }),
    caption: field(Schema.Boolean, { read: (annotation) => Option.some(annotation.getObject().get('Cap').asBoolean()), write: (annotation, value) => annotation.setLineCaption(value) }),
    captionOffset: field(Point, { read: (annotation) => Option.some(Point.fromTuple(annotation.getLineCaptionOffset())), write: (annotation, value) => annotation.setLineCaptionOffset(Point.toTuple(value)) }),
    leader: field(Schema.Struct({ length: Schema.Finite, extension: Length, offset: Length }), {
        read: (annotation) => Option.some({ length: annotation.getLineLeader(), extension: annotation.getLineLeaderExtension(), offset: annotation.getLineLeaderOffset() }),
        write: (annotation, { length, extension, offset }) => {
            annotation.setLineLeader(length);
            annotation.setLineLeaderExtension(extension);
            annotation.setLineLeaderOffset(offset);
        },
    }),
    modified: field(Schema.DateTimeUtc, { read: (annotation) => dated(annotation, 'M', () => annotation.getModificationDate()), write: (annotation, value) => annotation.setModificationDate(DateTime.toDateUtc(value)) }),
} as const;

const ACCESS: { readonly [K in keyof Values]: Access<Values[K]> } = FIELDS;

const optional = Struct.lambda<Optional>((row) => Schema.optionalKey(row.schema));

const fields = <const Keys extends readonly (keyof typeof FIELDS)[]>(keys: Keys) => Struct.map(Struct.pick(FIELDS, keys), optional);

const intents = <const S extends PDFAnnotationType>(subtype: S) => Schema.optionalKey(Schema.Literals(Struct.keys(INTENTS).filter((intent): intent is { readonly [K in keyof typeof INTENTS]: (typeof INTENTS)[K]['subtype'] extends S ? K : never }[keyof typeof INTENTS] => INTENTS[intent].subtype === subtype)));

const COMMON = ['contents', 'name', 'flags', 'color', 'opacity', 'language', 'modified'] as const;
const MARKUP = [...COMMON, 'author', 'subject', 'created', 'popup', 'richContents'] as const;
const SHAPE = fields([...MARKUP, 'rect', 'interior', 'border', 'effect']);
const TEXT_MARKUP = fields([...MARKUP, 'quads']);
const ATTACHED = fields([...MARKUP, 'rect', 'icon']);
const MEDIA = fields([...COMMON, 'rect']);
const BARE = fields(COMMON);

const CASES = {
    Text: fields([...MARKUP, 'rect', 'icon', 'open']),
    FreeText: { ...fields([...MARKUP, 'rect', 'border', 'effect', 'callout', 'appearance', 'justification', 'richDefaults']), intent: intents('FreeText') },
    Line: { ...fields([...MARKUP, 'line', 'interior', 'endings', 'border', 'caption', 'captionOffset', 'leader']), intent: intents('Line') },
    Square: SHAPE,
    Circle: SHAPE,
    Polygon: { ...fields([...MARKUP, 'vertices', 'interior', 'border', 'effect']), intent: intents('Polygon') },
    PolyLine: { ...fields([...MARKUP, 'vertices', 'interior', 'endings', 'border']), intent: intents('PolyLine') },
    Highlight: TEXT_MARKUP,
    Underline: TEXT_MARKUP,
    Squiggly: TEXT_MARKUP,
    StrikeOut: TEXT_MARKUP,
    Redact: fields([...MARKUP, 'rect', 'quads']),
    Stamp: { ...fields([...MARKUP, 'rect', 'icon']), intent: intents('Stamp') },
    Caret: fields([...MARKUP, 'rect']),
    Ink: fields([...MARKUP, 'ink', 'border']),
    FileAttachment: ATTACHED,
    Sound: ATTACHED,
    Movie: MEDIA,
    RichMedia: MEDIA,
    '3D': MEDIA,
    Screen: BARE,
    PrinterMark: BARE,
    TrapNet: BARE,
    Watermark: BARE,
    Projection: BARE,
} satisfies Record<Exclude<PDFAnnotationType, 'Widget' | 'Link' | 'Popup'>, Schema.Struct.Fields>;

const SHAPES: Partial<Record<PDFAnnotationType, Schema.Struct.Fields>> = CASES;

const Annotation = Schema.TaggedUnion(CASES);

const decoded = Schema.decodeUnknownEffect(Schema.toType(Annotation));

// --- [OPERATIONS] ----------------------------------------------------------------------

const entries = Effect.fnUntraced(function* (page: PDFPage, index: number, engine: Mupdf) {
    const held = yield* Effect.try({ try: () => page.getAnnotations(), catch: PdfError.of(ENGINE, `page ${index + 1} annotations`) });
    return yield* Effect.forEach(
        held,
        Effect.fnUntraced(function* (annotation) {
            const subject = `page ${index + 1} ${annotation.getType()} annotation`;
            const read = yield* Effect.try({
                try: () =>
                    pipe(
                        Option.fromNullishOr(SHAPES[annotation.getType()]),
                        Option.map((shape) => Struct.keys(ACCESS).filter((key) => key in shape)),
                        Option.getOrElse((): readonly (keyof Values)[] => []),
                        Record.fromIterableWith((key): readonly [string, Option.Option<unknown>] => [key, ACCESS[key].read(annotation, engine)]),
                        Record.getSomes,
                    ),
                catch: PdfError.of(ENGINE, subject),
            });
            const value = yield* decoded({ _tag: annotation.getType(), ...read }).pipe(Effect.mapError(PdfError.of({ _tag: 'Malformed' }, subject)));
            return [annotation, value] as const;
        }),
    );
});

const list = Effect.fn('Annotations.list')(function* (document: PDFDocument, index: number) {
    const engine = yield* Document.mupdf;
    const held = yield* entries(yield* Document.page(document, index), index, engine);
    return held.map(([, annotation]) => annotation);
}, Effect.scoped);

const add = Effect.fn('Annotations.add')(function* (document: PDFDocument, { page: index, group }: { readonly page: number; readonly group?: PDFObject }, annotation: typeof Annotation.Type) {
    const valid = yield* Schema.decodeEffect(Schema.toType(Annotation))(annotation);
    const written: Partial<Values> = valid;
    const engine = yield* Document.mupdf;
    const page = yield* Document.page(document, index);
    yield* Effect.try({
        try: () => {
            const target = page.createAnnotation(valid._tag);
            Struct.keys(ACCESS).forEach(<K extends keyof Values>(key: K) => {
                const value = written[key];
                if (value !== undefined) {
                    ACCESS[key].write(target, value, engine);
                }
            });
            if (group !== undefined) {
                target.getObject().put('OC', group);
            }
            target.update();
        },
        catch: PdfError.of(ENGINE, `page ${index + 1} ${valid._tag} annotation`),
    });
}, Effect.scoped);

const remove = Effect.fn('Annotations.remove')(function* (document: PDFDocument, index: number, predicate: (annotation: typeof Annotation.Type) => boolean) {
    const engine = yield* Document.mupdf;
    const page = yield* Document.page(document, index);
    const doomed = (yield* entries(page, index, engine)).filter(([, annotation]) => predicate(annotation));
    yield* Effect.try({
        try: () => {
            doomed.forEach(([target]) => {
                page.deleteAnnotation(target);
            });
        },
        catch: PdfError.of(ENGINE, `page ${index + 1} annotation removal`),
    });
    return doomed.length;
}, Effect.scoped);

const redact = Effect.fn('Annotations.redact')(function* (
    document: PDFDocument,
    index: number,
    { areas, blackBoxes, images, lineArt, text: glyphs }: { readonly areas: Array.NonEmptyReadonlyArray<Box>; readonly blackBoxes?: boolean; readonly images?: keyof typeof IMAGES; readonly lineArt?: keyof typeof LINE_ART; readonly text?: keyof typeof TEXT },
) {
    const engine = yield* Document.mupdf;
    const page = yield* Document.page(document, index);
    yield* Effect.try({
        try: () => {
            const target = page.createAnnotation('Redact');
            target.setRect(rect(Array.reduce(Array.tailNonEmpty(areas), Array.headNonEmpty(areas), (held, area) => held.union(area))));
            target.setQuadPoints(areas.map((area) => corners(Quad.fromBox(area))));
            target.applyRedaction(blackBoxes === undefined ? undefined : Number.Number(blackBoxes), images === undefined ? undefined : IMAGES[images](engine.PDFPage), lineArt === undefined ? undefined : LINE_ART[lineArt](engine.PDFPage), glyphs === undefined ? undefined : TEXT[glyphs](engine.PDFPage));
        },
        catch: PdfError.of(ENGINE, `page ${index + 1} redaction`),
    });
}, Effect.scoped);

const stamp = Effect.fn('Annotations.stamp')(function* (document: PDFDocument, pages: readonly number[], { behind = false, group, ...request }: Stamping & { readonly behind?: boolean; readonly group?: PDFObject }) {
    const { content, placement, opacity = 1 } = yield* Schema.decodeEffect(Schema.toType(Stamping))(request);
    const drawing = PdfError.of(ENGINE, 'stamp drawing');
    const engine = yield* Document.mupdf;
    const targets = yield* Effect.forEach(pages, (index) => Document.page(document, index));
    const buffer = yield* Document.acquire(() => new engine.Buffer(), 'stamp buffer');
    const writer = yield* Document.acquire(() => new engine.DocumentWriter(buffer, 'pdf', ''), 'stamp writer');
    const device = yield* Document.acquire(() => writer.beginPage([0, 0, placement.width, placement.height]), 'stamp page');
    yield* Content.match(content, {
        Image: Effect.fnUntraced(function* ({ bytes }) {
            const image = yield* Document.acquire(() => new engine.Image(bytes), 'stamp image', { _tag: 'Malformed' });
            const natural = { width: image.getWidth() / image.getXResolution(), height: image.getHeight() / image.getYResolution() };
            const scale = Math.min(placement.width / natural.width, placement.height / natural.height);
            yield* Effect.try({
                try: () => device.fillImage(image, [natural.width * scale, 0, 0, natural.height * scale, (placement.width - natural.width * scale) / 2, (placement.height - natural.height * scale) / 2], opacity),
                catch: drawing,
            });
        }),
        Text: Effect.fnUntraced(function* ({ text: shown, font, size, program, color: paint = [0] as const }) {
            const face = yield* Document.acquire(() => (program === undefined ? new engine.Font(font) : new engine.Font(font, program)), `font ${font}`, program === undefined ? { _tag: 'Missing' } : { _tag: 'Malformed' });
            const glyphs = yield* Document.acquire(() => new engine.Text(), 'stamp text');
            yield* Effect.try({
                try: () => {
                    glyphs.showString(face, [size, 0, 0, -size, 0, 0], shown);
                    const [minX, minY, maxX, maxY] = glyphs.getBounds(null, engine.Matrix.identity);
                    device.fillText(glyphs, engine.Matrix.translate((placement.width - minX - maxX) / 2, (placement.height - minY - maxY) / 2), SPACES[paint.length](engine.ColorSpace), [...paint], opacity);
                },
                catch: drawing,
            });
        }),
    });
    yield* Effect.try({
        try: () => {
            writer.endPage();
            writer.close();
        },
        catch: drawing,
    });
    const source = yield* Document.page(yield* Document.open(buffer.asUint8Array().slice()), 0);
    const form = yield* Effect.try({
        try: () => {
            const owner = source.getObject();
            return document.addStream(owner.get('Contents').readStream(), {
                Type: 'XObject',
                Subtype: 'Form',
                BBox: document.graftObject(owner.get('MediaBox')),
                Resources: document.graftObject(owner.get('Resources')),
                ...(group === undefined ? {} : { OC: group }),
            });
        },
        catch: PdfError.of(ENGINE, 'stamp form'),
    });
    yield* Effect.forEach(
        targets,
        Effect.fnUntraced(function* (target) {
            const placing = PdfError.of(ENGINE, 'stamp placement');
            const xobjects = yield* Effect.try({
                try: () => {
                    const owner = target.getObject();
                    const inherited = owner.getInheritable('Resources');
                    const resources = inherited.isNull() ? document.newDictionary() : inherited;
                    const held = resources.get('XObject');
                    const dictionary = held.isNull() ? document.newDictionary() : held;
                    if (owner.get('Resources').isNull()) {
                        owner.put('Resources', resources);
                    }
                    resources.put('XObject', dictionary);
                    return dictionary;
                },
                catch: placing,
            });
            const taken = new Set<string>();
            xobjects.forEach((_, key) => {
                taken.add(`${key}`);
            });
            const name = yield* Effect.fromOption(
                Array.findFirst(
                    Array.range(0, taken.size).map((ordinal) => `Stamp${ordinal}`),
                    (candidate) => !taken.has(candidate) || xobjects.get(candidate).asIndirect() === form.asIndirect(),
                ),
            );
            yield* Effect.try({
                try: () => {
                    const owner = target.getObject();
                    const contents = owner.get('Contents');
                    const existing = contents.isArray()
                        ? Array.allocate(contents.length)
                              .keys()
                              .map((item) => contents.get(item))
                              .toArray()
                        : [contents].filter((held) => !held.isNull());
                    const matrix = engine.Matrix.concat(engine.Matrix.concat(source.getTransform(), engine.Matrix.translate(placement.x, placement.y)), engine.Matrix.invert(target.getTransform()));
                    const drawn = document.addStream(`q ${matrix.join(' ')} cm /${name} Do Q`, {});
                    xobjects.put(name, form);
                    owner.put('Contents', behind ? [drawn, ...existing] : [document.addStream('q', {}), ...existing, document.addStream('Q', {}), drawn]);
                },
                catch: placing,
            });
        }),
        { discard: true },
    );
}, Effect.scoped);

const flatten = (document: PDFDocument, { annotations, widgets }: { readonly annotations?: boolean; readonly widgets?: boolean } = {}): Effect.Effect<void, PdfError> => Effect.try({ try: () => document.bake(annotations, widgets), catch: PdfError.of(ENGINE, 'annotation flattening') });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Annotations = { Annotation, Content, list, add, remove, redact, stamp, flatten } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Annotations };
