import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, DateTime, Effect, Number, Option, pipe, Predicate, Record, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import type { AnnotColor, ColorSpace, Device, PDFAnnotation, PDFAnnotationBorderEffect, PDFAnnotationBorderStyle, PDFAnnotationIntent, PDFAnnotationLineEndingStyle, PDFAnnotationType, PDFPage } from 'mupdf';
import { PdfDocument } from '#/document';
import { Mupdf } from '#/engines/mupdf';
import { PdfObject } from '#/engines/object';
import { PdfError } from '#/errors';
import type { Page } from '#/page';

// --- [VALUES] --------------------------------------------------------------------------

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
const IMAGES = { None: ({ REDACT_IMAGE_NONE }) => REDACT_IMAGE_NONE, Remove: ({ REDACT_IMAGE_REMOVE }) => REDACT_IMAGE_REMOVE, Pixels: ({ REDACT_IMAGE_PIXELS }) => REDACT_IMAGE_PIXELS, UnlessInvisible: ({ REDACT_IMAGE_UNLESS_INVISIBLE }) => REDACT_IMAGE_UNLESS_INVISIBLE } satisfies Record<
    string,
    (statics: typeof PDFPage) => number
>;
const LINE_ART = { None: ({ REDACT_LINE_ART_NONE }) => REDACT_LINE_ART_NONE, Covered: ({ REDACT_LINE_ART_REMOVE_IF_COVERED }) => REDACT_LINE_ART_REMOVE_IF_COVERED, Touched: ({ REDACT_LINE_ART_REMOVE_IF_TOUCHED }) => REDACT_LINE_ART_REMOVE_IF_TOUCHED } satisfies Record<string, (statics: typeof PDFPage) => number>;
const TEXT = { Remove: ({ REDACT_TEXT_REMOVE }) => REDACT_TEXT_REMOVE, None: ({ REDACT_TEXT_NONE }) => REDACT_TEXT_NONE } satisfies Record<string, (statics: typeof PDFPage) => number>;
const SPACES = { 1: ({ DeviceGray }) => DeviceGray, 3: ({ DeviceRGB }) => DeviceRGB, 4: ({ DeviceCMYK }) => DeviceCMYK } satisfies Record<(typeof Color.Type)['length'], (spaces: typeof ColorSpace) => ColorSpace>;

// --- [TYPES] ---------------------------------------------------------------------------

type Library = Mupdf['library'];

interface Access<A> {
    read(annotation: PDFAnnotation, library: Library, page: Page): Option.Option<A>;
    write(annotation: PDFAnnotation, value: A, library: Library, page: Page): void;
}

interface Optional extends Struct.Lambda {
    <const Row extends { readonly schema: Schema.Top }>(row: Row): Schema.optionalKey<Row['schema']>;
    readonly '~lambda.out': this['~lambda.in'] extends { readonly schema: infer S extends Schema.Top } ? Schema.optionalKey<S> : never;
}

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

const Color = Schema.Union([Schema.Tuple([Unit]), Schema.Tuple([Unit, Unit, Unit]), Schema.Tuple([Unit, Unit, Unit, Unit])]);

const Ending = Schema.Literals(Struct.keys(ENDINGS));

const CalloutLine = Schema.Union([Schema.Tuple([Point, Point]), Schema.Tuple([Point, Point, Point])]);

const StampContent = Schema.TaggedUnion({
    Image: { bytes: Schema.Uint8Array },
    Text: { text: Schema.NonEmptyString, font: Schema.NonEmptyString, size: Schema.Finite.check(Schema.isGreaterThan(0)), program: Schema.optionalKey(Schema.Uint8Array), color: Schema.optionalKey(Color) },
    Page: { document: Schema.declare((value): value is PdfDocument => value instanceof PdfDocument), index: Schema.Natural },
});

const Stamp = Schema.Struct({ content: StampContent, placement: Box.NonEmpty, opacity: Schema.optionalKey(Unit), angle: Schema.optionalKey(Schema.Finite), behind: Schema.optionalKey(Schema.Boolean), group: Schema.optionalKey(Schema.Int) });

const isColor = Schema.is(Color);
const isCalloutLine = Schema.is(CalloutLine);

const text = (value: string | null): Option.Option<string> => Option.filter(Option.fromNullOr(value), String.isNonEmpty);

const color = (value: AnnotColor): Option.Option<typeof Color.Type> => Option.liftPredicate(value, isColor);

const readDate = (annotation: PDFAnnotation, key: 'CreationDate' | 'M', date: () => Date): Option.Option<DateTime.Utc> => (annotation.getObject().get(key).isNull() ? Option.none() : Option.some(DateTime.fromDateUnsafe(date())));

const field = <S extends Schema.Top>(schema: S, access: Access<S['Type']>) => ({ schema, ...access });

const FIELDS = {
    rect: field(Box, { read: (annotation) => Option.some(Box.fromTuple(annotation.getRect())), write: (annotation, value) => annotation.setRect(value.toTuple()) }),
    line: field(Schema.Tuple([Point, Point]), { read: (annotation) => pipe(annotation.getLine().map(Point.fromTuple), Option.liftPredicate(Predicate.isTupleOf(2))), write: (annotation, [start, end]) => annotation.setLine(Point.toTuple(start), Point.toTuple(end)) }),
    vertices: field(Schema.Array(Point), { read: (annotation) => Option.some(annotation.getVertices().map(Point.fromTuple)), write: (annotation, value) => annotation.setVertices(value.map(Point.toTuple)) }),
    ink: field(Point.pipe(Schema.Array, Schema.Array), { read: (annotation) => Option.some(annotation.getInkList().map((stroke) => stroke.map(Point.fromTuple))), write: (annotation, value) => annotation.setInkList(value.map((stroke) => stroke.map(Point.toTuple))) }),
    quads: field(Schema.Array(Quad), { read: (annotation) => Option.some(annotation.getQuadPoints().map(Quad.fromTuple)), write: (annotation, value) => annotation.setQuadPoints(value.map((quad) => quad.toTuple())) }),
    contents: field(Schema.String, { read: (annotation) => text(annotation.getContents()), write: (annotation, value) => annotation.setContents(value) }),
    richContents: field(Schema.String, { read: (annotation) => text(annotation.getRichContents()), write: (annotation, value) => annotation.setRichContents(annotation.getContents(), value) }),
    richDefaults: field(Schema.String, { read: (annotation) => text(annotation.getRichDefaults()), write: (annotation, value) => annotation.setRichDefaults(value) }),
    name: field(Schema.String, { read: (annotation) => text(annotation.getName()), write: (annotation, value) => annotation.setName(value) }),
    author: field(Schema.String, { read: (annotation) => text(annotation.getAuthor()), write: (annotation, value) => annotation.setAuthor(value) }),
    subject: field(Schema.String, { read: (annotation) => text(annotation.getSubject()), write: (annotation, value) => annotation.setSubject(value) }),
    language: field(Schema.String, { read: (annotation) => text(annotation.getLanguage()), write: (annotation, value) => annotation.setLanguage(value) }),
    created: field(Schema.DateTimeUtc, { read: (annotation) => readDate(annotation, 'CreationDate', () => annotation.getCreationDate()), write: (annotation, value) => annotation.setCreationDate(DateTime.toDateUtc(value)) }),
    flags: field(Schema.ReadonlySet(Schema.Literals(Struct.keys(FLAGS))), {
        read: (annotation, { PDFAnnotation: statics }) => Option.some(new Set(Struct.keys(FLAGS).filter((flag) => (annotation.getFlags() & FLAGS[flag](statics)) !== 0))),
        write: (annotation, value, { PDFAnnotation: statics }) => annotation.setFlags(Number.sumAll(value.values().map((flag) => FLAGS[flag](statics)))),
    }),
    color: field(Color, { read: (annotation) => color(annotation.getColor()), write: (annotation, value) => annotation.setColor([...value]) }),
    interiorColor: field(Color, { read: (annotation) => color(annotation.getInteriorColor()), write: (annotation, value) => annotation.setInteriorColor([...value]) }),
    opacity: field(Unit, { read: (annotation) => Option.some(annotation.getOpacity()), write: (annotation, value) => annotation.setOpacity(value) }),
    popup: field(Box, { read: (annotation) => (annotation.getObject().get('Popup').isNull() ? Option.none() : Option.some(Box.fromTuple(annotation.getPopup()))), write: (annotation, value) => annotation.setPopup(value.toTuple()) }),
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
    border: field(Schema.Struct({ width: Box.Extent, style: Schema.Literals(Struct.keys(BORDERS)), dashes: Schema.Array(Box.Extent) }), {
        read: (annotation) => Option.some({ width: annotation.getBorderWidth(), style: annotation.getBorderStyle(), dashes: annotation.getBorderDashPattern() }),
        write: (annotation, { width, style, dashes }) => {
            annotation.setBorderWidth(width);
            annotation.setBorderStyle(style);
            annotation.setBorderDashPattern([...dashes]);
        },
    }),
    borderEffect: field(Schema.Struct({ style: Schema.Literals(Struct.keys(EFFECTS)), intensity: Box.Extent }), {
        read: (annotation) => Option.some({ style: annotation.getBorderEffect(), intensity: annotation.getBorderEffectIntensity() }),
        write: (annotation, { style, intensity }) => {
            annotation.setBorderEffect(style);
            annotation.setBorderEffectIntensity(intensity);
        },
    }),
    defaultAppearance: field(Schema.Struct({ font: Schema.NonEmptyString, size: Box.Extent, color: Schema.optionalKey(Color) }), {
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
        read: (annotation, _, { transform }) =>
            PdfObject.present(annotation.getObject().get('CL')).pipe(
                Option.filter(() => annotation.getIntent() === INTENTS.FreeTextCallout.engine),
                Option.map((held) => Array.chunksOf(PdfObject.elements(held), 2).map(([x, y = x]) => transform.apply(Point.of(x.asNumber(), y.asNumber())))),
                Option.filter(isCalloutLine),
                Option.map((line) => ({ line, style: annotation.getCalloutStyle() })),
            ),
        write: (annotation, { line, style }, _, { user }) => {
            annotation.getObject().put(
                'CL',
                line.flatMap((point) => Point.toTuple(user.apply(point))),
            );
            annotation.setCalloutStyle(style);
        },
    }),
    caption: field(Schema.Boolean, { read: (annotation) => Option.some(annotation.getObject().get('Cap').asBoolean()), write: (annotation, value) => annotation.setLineCaption(value) }),
    captionOffset: field(Point, { read: (annotation) => Option.some(Point.fromTuple(annotation.getLineCaptionOffset())), write: (annotation, value) => annotation.setLineCaptionOffset(Point.toTuple(value)) }),
    leader: field(Schema.Struct({ length: Schema.Finite, extension: Box.Extent, offset: Box.Extent }), {
        read: (annotation) => Option.some({ length: annotation.getLineLeader(), extension: annotation.getLineLeaderExtension(), offset: annotation.getLineLeaderOffset() }),
        write: (annotation, { length, extension, offset }) => {
            annotation.setLineLeader(length);
            annotation.setLineLeaderExtension(extension);
            annotation.setLineLeaderOffset(offset);
        },
    }),
    modified: field(Schema.DateTimeUtc, { read: (annotation) => readDate(annotation, 'M', () => annotation.getModificationDate()), write: (annotation, value) => annotation.setModificationDate(DateTime.toDateUtc(value)) }),
} as const;

type Values = { readonly [K in keyof typeof FIELDS]: (typeof FIELDS)[K]['schema']['Type'] };

const ACCESS: { readonly [K in keyof Values]: Access<Values[K]> } = FIELDS;

const optional = Struct.lambda<Optional>((row) => Schema.optionalKey(row.schema));

const fields = <const Keys extends readonly (keyof typeof FIELDS)[]>(keys: Keys) => Struct.map(Struct.pick(FIELDS, keys), optional);

const intents = <const S extends PDFAnnotationType>(subtype: S) => Schema.optionalKey(Schema.Literals(Struct.keys(INTENTS).filter((intent): intent is { readonly [K in keyof typeof INTENTS]: (typeof INTENTS)[K]['subtype'] extends S ? K : never }[keyof typeof INTENTS] => INTENTS[intent].subtype === subtype)));

const COMMON = ['contents', 'name', 'flags', 'color', 'opacity', 'language', 'modified'] as const;
const MARKUP = [...COMMON, 'author', 'subject', 'created', 'popup', 'richContents'] as const;
const SHAPE = fields([...MARKUP, 'rect', 'interiorColor', 'border', 'borderEffect']);
const TEXT_MARKUP = fields([...MARKUP, 'quads']);
const ICON_FIELDS = fields([...MARKUP, 'rect', 'icon']);
const MEDIA = fields([...COMMON, 'rect']);
const COMMON_FIELDS = fields(COMMON);

const CASES = {
    Text: fields([...MARKUP, 'rect', 'icon', 'open']),
    FreeText: { ...fields([...MARKUP, 'rect', 'border', 'borderEffect', 'callout', 'defaultAppearance', 'justification', 'richDefaults']), intent: intents('FreeText') },
    Line: { ...fields([...MARKUP, 'line', 'interiorColor', 'endings', 'border', 'caption', 'captionOffset', 'leader']), intent: intents('Line') },
    Square: SHAPE,
    Circle: SHAPE,
    Polygon: { ...fields([...MARKUP, 'vertices', 'interiorColor', 'border', 'borderEffect']), intent: intents('Polygon') },
    PolyLine: { ...fields([...MARKUP, 'vertices', 'interiorColor', 'endings', 'border']), intent: intents('PolyLine') },
    Highlight: TEXT_MARKUP,
    Underline: TEXT_MARKUP,
    Squiggly: TEXT_MARKUP,
    StrikeOut: TEXT_MARKUP,
    Redact: fields([...MARKUP, 'rect', 'quads']),
    Stamp: { ...fields([...MARKUP, 'rect', 'icon']), intent: intents('Stamp') },
    Caret: fields([...MARKUP, 'rect']),
    Ink: fields([...MARKUP, 'ink', 'border']),
    FileAttachment: ICON_FIELDS,
    Sound: ICON_FIELDS,
    Movie: MEDIA,
    RichMedia: MEDIA,
    '3D': MEDIA,
    Screen: COMMON_FIELDS,
    PrinterMark: COMMON_FIELDS,
    TrapNet: COMMON_FIELDS,
    Watermark: COMMON_FIELDS,
    Projection: COMMON_FIELDS,
} satisfies Record<Exclude<PDFAnnotationType, 'Widget' | 'Link' | 'Popup'>, Schema.Struct.Fields>;

const SHAPES: Partial<Record<PDFAnnotationType, Schema.Struct.Fields>> = CASES;

type AnnotationValue = Schema.TaggedUnion<{ readonly [K in keyof typeof CASES]: Schema.TaggedStruct<K, (typeof CASES)[K]> }>['Type'];

const Annotation = Object.assign(Schema.TaggedUnion(CASES), {
    StampContent,
    Stamp,
    list: Effect.fn('Annotation.list')((page: Page) => Effect.map(held(page), Array.map(Struct.get('annotation')))),
    add: Effect.fn('Annotation.add')(function* (page: Page, annotation: AnnotationValue, { group }: { readonly group?: number } = {}) {
        const written: Partial<Values> = yield* decodeAnnotation(annotation).pipe(Effect.mapError(PdfError.from({ _tag: 'Invalid' }, `${annotation._tag} annotation`)));
        yield* page.use((loaded, pdf, library) => {
            const target = loaded.createAnnotation(annotation._tag);
            Struct.keys(ACCESS).forEach(<K extends keyof Values>(key: K) => Array.fromNullishOr(written[key]).forEach((value) => ACCESS[key].write(target, value, library, page)));
            Array.fromNullishOr(group).forEach((object) => {
                target.getObject().put('OC', pdf.newIndirect(object));
            });
            target.update();
        });
    }),
    remove: Effect.fn('Annotation.remove')(function* (page: Page, predicate: (annotation: AnnotationValue) => boolean) {
        const matching = (yield* held(page)).filter(({ annotation }) => predicate(annotation));
        yield* page.use((loaded) => matching.forEach(({ handle }) => loaded.deleteAnnotation(handle)));
        return matching.length;
    }),
    redact: Effect.fn('Annotation.redact')(
        (page: Page, { areas, blackBoxes, images, lineArt, text: glyphs }: { readonly areas?: Array.NonEmptyReadonlyArray<Box | Quad>; readonly blackBoxes?: boolean; readonly images?: keyof typeof IMAGES; readonly lineArt?: keyof typeof LINE_ART; readonly text?: keyof typeof TEXT } = {}) =>
            page.use((loaded, _, { PDFPage: statics }) => {
                const methods = [images === undefined ? undefined : IMAGES[images](statics), lineArt === undefined ? undefined : LINE_ART[lineArt](statics), glyphs === undefined ? undefined : TEXT[glyphs](statics)] as const;
                UndefinedOr.match(areas, {
                    onUndefined: () => loaded.applyRedactions(blackBoxes, ...methods),
                    onDefined: (given) => {
                        const quads = Array.map(given, (area) => ('upperLeft' in area ? area : Quad.fromBox(area)));
                        const target = loaded.createAnnotation('Redact');
                        target.setRect(Box.unionAll(Array.map(quads, ({ bounds }) => bounds)).value.toTuple());
                        target.setQuadPoints(quads.map((quad) => quad.toTuple()));
                        target.applyRedaction(UndefinedOr.map(blackBoxes, Number.Number), ...methods);
                    },
                });
            }),
    ),
    stamp: Effect.fn('Annotation.stamp')(function* (document: PdfDocument, pages: readonly number[], stamp: typeof Stamp.Type) {
        const { content, placement, opacity = 1, angle = 0, behind = false, group } = yield* decodeStamp(stamp).pipe(Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'stamp')));
        const source = yield* StampContent.match(content, {
            Image: ({ bytes }) =>
                sheet(document, placement, { _tag: 'Malformed' }, (device, library, own) => {
                    const image = own(new library.Image(bytes));
                    const natural = { width: image.getWidth() / image.getXResolution(), height: image.getHeight() / image.getYResolution() };
                    const scale = Math.min(placement.width / natural.width, placement.height / natural.height);
                    device.fillImage(image, [natural.width * scale, 0, 0, natural.height * scale, (placement.width - natural.width * scale) / 2, (placement.height - natural.height * scale) / 2], 1);
                }),
            Text: ({ text: shown, font, size, program, color: paint = [0] as const }) =>
                sheet(document, placement, { _tag: program === undefined ? 'Missing' : 'Malformed' }, (device, library, own) => {
                    const glyphs = own(new library.Text());
                    glyphs.showString(own(program === undefined ? new library.Font(font) : new library.Font(font, program)), [size, 0, 0, -size, 0, 0], shown);
                    const { center } = Box.fromTuple(glyphs.getBounds(null, library.Matrix.identity));
                    device.fillText(glyphs, library.Matrix.translate(placement.width / 2 - center.x, placement.height / 2 - center.y), SPACES[paint.length](library.ColorSpace), [...paint], 1);
                }),
            Page: ({ document: drawn, index }) => Effect.succeed({ document: drawn, index }),
        });
        const [embedded] = yield* document.embed(source.document, [source.index]);
        const { form, bounds, transform } = yield* Effect.fromNullishOr(embedded).pipe(Effect.orDie);
        const fitted = yield* Effect.fromOption(Transform.viewport(bounds, placement), () => PdfError.of({ _tag: 'Malformed' }, 'stamp'));
        const state = yield* document.use('stamp', (pdf) => pdf.addObject({ Type: 'ExtGState', ca: opacity, CA: opacity }).asIndirect());
        yield* document
            .pages(
                (page) =>
                    page.paint(
                        (register) => {
                            const matrix = [fitted, Transform.rotate((angle * Math.PI) / 180, placement.center), page.user].reduce((placed, next) => placed.compose(next), transform).toTuple();
                            const drawn = `/${register('ExtGState', state)} gs ${PdfObject.operands(matrix)} cm /${register('XObject', form)} Do`;
                            return group === undefined ? drawn : `/OC /${register('Properties', group)} BDC ${drawn} EMC`;
                        },
                        { behind },
                    ),
                pages,
            )
            .pipe(Stream.runDrain);
    }, Effect.scoped),
    flatten: Effect.fn('Annotation.flatten')((document: PdfDocument, { annotations = true, widgets = true }: { readonly annotations?: boolean; readonly widgets?: boolean } = {}) => document.use('annotation flattening', (pdf) => pdf.bake(annotations, widgets))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStamp = Schema.decodeEffect(Schema.toType(Stamp));

const decodeAnnotation = Schema.decodeUnknownEffect(Schema.toType(Schema.TaggedUnion(CASES)));

const held = Effect.fnUntraced(function* (page: Page) {
    const read = yield* page.use((loaded, _, library) =>
        loaded.getAnnotations().map((handle) => {
            const shape = Option.fromNullishOr(SHAPES[handle.getType()]);
            const keys = Struct.keys(ACCESS).filter((key) => Option.exists(shape, (declared) => key in declared));
            return { handle, value: { _tag: handle.getType(), ...Record.getSomes(Record.fromIterableWith(keys, (key): readonly [string, Option.Option<unknown>] => [key, ACCESS[key].read(handle, library, page)])) } };
        }),
    );
    return yield* Effect.forEach(read, ({ handle, value }) => Effect.mapBoth(decodeAnnotation(value), { onFailure: PdfError.from({ _tag: 'Malformed' }, `page ${page.index + 1} ${value._tag} annotation`), onSuccess: (annotation) => ({ handle, annotation }) }));
});

const sheet = (document: PdfDocument, { width, height }: Box, reason: PdfError['reason'], draw: (device: Device, library: Library, own: Parameters<Parameters<Page['use']>[0]>[3]) => void) =>
    document
        .use(
            'stamp',
            (_, library, own) =>
                Mupdf.compose('pdf', [{ bounds: [0, 0, width, height], draw: (device) => draw(device, library, own) }], {}, library, own)
                    .asUint8Array()
                    .slice(),
            reason,
        )
        .pipe(
            Effect.flatMap((bytes) => PdfDocument.open(bytes)),
            Effect.map((made) => ({ document: made, index: 0 })),
        );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Annotation };
