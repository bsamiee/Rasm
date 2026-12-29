import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { SearchMatcher } from '@rasm/search/matcher';
import type indesign from 'adobe:indesign';
import { Array, Effect, Equal, flow, Match, Number, Option, Predicate, Record, Result, Schema, SchemaTransformation, Struct } from 'effect';
import { InDesign } from '#/application';
import { Fields } from '#/fields';
import { findChange } from '#/find-change';
import { InDesignObject } from '#/object';
import { PreflightProcess } from '#/preflight-process';
import { InDesignText } from '#/text';
import { TextSettings } from '#/text-settings';

// --- [TYPES] ---------------------------------------------------------------------------

const CollectionReference = Schema.Struct({ type: Schema.String, specifier: Schema.OptionFromOptionalKey(Schema.String), length: Schema.Int });
const Count = Schema.Struct({ length: Schema.Int }).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.transform({ decode: Struct.get('length'), encode: (length) => ({ length }) })));

// --- [DOCUMENT]

const Layer = Schema.TaggedStruct('Layer', { index: Schema.Int, ...Struct.Record(['visible', 'locked', 'printable', 'ignoreWrap'] satisfies readonly (keyof indesign.Layer)[], Schema.Boolean), layerColor: Schema.Json, pageItems: CollectionReference } satisfies Fields<indesign.Layer>);
const Link = Schema.TaggedStruct('Link', { status: Schema.String, filePath: Schema.String, linkResourceURI: Schema.String, linkType: Schema.String, needed: Schema.Boolean, edited: Schema.Boolean, size: Schema.Finite, date: Schema.String, parent: Specifier.Reference } satisfies Fields<indesign.Link>);
const Page = Schema.TaggedStruct('Page', {
    documentOffset: Schema.Int,
    side: Schema.String,
    extent: Schema.Struct(Struct.Record(['top', 'left', 'bottom', 'right'], Schema.Finite)),
    parent: Specifier.Reference,
    appliedMaster: Schema.OptionFromOptionalKey(Specifier.Reference),
    appliedSection: Specifier.Reference,
    marginPreferences: Schema.Struct({ top: Schema.Finite, bottom: Schema.Finite, left: Schema.Finite, right: Schema.Finite, columnsPositions: Schema.Array(Schema.Finite) } satisfies Fields<indesign.MarginPreference>),
    pageItems: CollectionReference,
    masterPageItems: Count,
} satisfies Fields<indesign.Page, 'extent'>);
const spreadFields = { index: Schema.Int, showMasterItems: Schema.Boolean, appliedMaster: Schema.OptionFromOptionalKey(Specifier.Reference), pages: Schema.Array(Specifier.Reference.mapFields(Struct.assign(Struct.pick(Page.fields, ['side', 'extent'])))), pageItems: CollectionReference } satisfies Fields<
    indesign.Spread | indesign.MasterSpread
>;
const Spread = Schema.TaggedStruct('Spread', { ...spreadFields, allowPageShuffle: Schema.Boolean } satisfies Fields<indesign.Spread>);
const MasterSpread = Schema.TaggedStruct('MasterSpread', { ...spreadFields, namePrefix: Schema.String, baseName: Schema.String } satisfies Fields<indesign.MasterSpread>);
const paragraphFields = {
    nestedGrepStyles: Schema.Array(Schema.Struct({ grepExpression: Schema.String, appliedCharacterStyle: Specifier.Reference } satisfies Fields<indesign.NestedGrepStyle>)),
    nestedStyles: Schema.Array(Schema.Struct({ appliedCharacterStyle: Specifier.Reference, delimiter: Schema.Json, repetition: Schema.Int, inclusive: Schema.Boolean } satisfies Fields<indesign.NestedStyle>)),
    nestedLineStyles: Schema.Array(Schema.Struct({ appliedCharacterStyle: Specifier.Reference, lineCount: Schema.Int, repeatLast: Schema.Int } satisfies Fields<indesign.NestedLineStyle>)),
    tabList: Schema.Array(Schema.Struct({ position: Schema.Finite, alignment: Schema.String, leader: Schema.String, alignmentCharacter: Schema.String } satisfies Fields<indesign.TabStop>)),
    bulletsAndNumberingListType: Schema.String,
    numberingLevel: Schema.Int,
    bulletChar: Schema.Struct({ characterValue: Schema.Int } satisfies Fields<indesign.Bullet>),
    numberingFormat: Schema.Json,
    settings: TextSettings,
} satisfies Fields<indesign.ParagraphStyle | indesign.Text | indesign.TextDefault, 'settings'>;
const Document = Schema.TaggedStruct('Document', {
    saved: Schema.Boolean,
    modified: Schema.Boolean,
    fullName: Schema.OptionFromOptionalKey(Schema.String),
    windows: Schema.Array(Specifier.Reference),
    documentPreferences: Schema.Struct({ intent: Schema.String, facingPages: Schema.Boolean, pageWidth: Schema.Finite, pageHeight: Schema.Finite } satisfies Fields<indesign.DocumentPreference>),
    viewPreferences: Schema.Struct({ horizontalMeasurementUnits: Schema.String, verticalMeasurementUnits: Schema.String, rulerOrigin: Schema.String } satisfies Fields<indesign.ViewPreference>),
    pages: CollectionReference,
    spreads: CollectionReference,
    masterSpreads: Schema.Array(Specifier.Reference.mapFields(Struct.assign({ pages: CollectionReference } satisfies Fields<indesign.MasterSpread>))),
    sections: Schema.Array(Specifier.Reference.mapFields(Struct.assign({ pageStart: Specifier.Reference, length: Schema.Int, pageNumberStart: Schema.Int, continueNumbering: Schema.Boolean } satisfies Fields<indesign.Section>))),
    layers: Schema.Array(Specifier.Reference.mapFields(Struct.assign(Struct.pick(Layer.fields, ['visible', 'locked', 'printable'])))),
    stories: CollectionReference,
    oversetStories: Schema.Array(Schema.String),
    links: Schema.Record(Schema.String, Schema.Int),
    fonts: Schema.Array(Schema.Struct({ name: Schema.String, status: Schema.String } satisfies Fields<indesign.Font>)),
    swatches: Schema.Array(Specifier.Reference),
    placeGuns: Schema.Struct({ loaded: Schema.Boolean, pageItems: CollectionReference } satisfies Fields<indesign.PlaceGun>),
    ...Struct.Record(['allParagraphStyles', 'allCharacterStyles', 'allObjectStyles', 'allTableStyles', 'allCellStyles'] satisfies readonly (keyof indesign.Document)[], Count),
    preflightOptions: Schema.Struct({
        ...Struct.Record(['preflightOff', 'preflightIncludeObjectsOnPasteboard', 'preflightIncludeNonprintingObjects'] satisfies readonly (keyof indesign.PreflightOption)[], Schema.Boolean),
        ...Struct.Record(['preflightProfilePolicy', 'preflightScope', 'preflightWhichLayers'] satisfies readonly (keyof indesign.PreflightOption)[], Schema.String),
        preflightWorkingProfile: Schema.Union([Schema.String, Specifier.Reference]),
    } satisfies Fields<indesign.PreflightOption>),
    activeProcess: Schema.OptionFromOptionalKey(Specifier.Reference),
    textDefaults: Schema.Struct(paragraphFields),
} satisfies Fields<indesign.Document, 'oversetStories'>);

// --- [SWATCHES]

const swatchFields = { parentColorGroup: Schema.OptionFromOptionalKey(Specifier.Reference) } satisfies Fields<indesign.AnySwatch>;
const Swatch = Schema.TaggedStruct('Swatch', swatchFields);
const Color = Schema.TaggedStruct('Color', { ...swatchFields, model: Schema.String, space: Schema.String, colorValue: Schema.Array(Schema.Finite) } satisfies Fields<indesign.Color>);
const Tint = Schema.TaggedStruct('Tint', { ...swatchFields, baseColor: Specifier.Reference, tintValue: Schema.Finite } satisfies Fields<indesign.Tint>);
const Gradient = Schema.TaggedStruct('Gradient', { ...swatchFields, type: Schema.String, gradientStops: Schema.Array(Schema.Struct({ stopColor: Specifier.Reference, location: Schema.Finite, midpoint: Schema.Finite } satisfies Fields<indesign.GradientStop>)) } satisfies Fields<indesign.Gradient>);
const MixedInk = Schema.TaggedStruct('MixedInk', { ...swatchFields, baseColor: Specifier.Reference, inkPercentages: Schema.Array(Schema.Finite) } satisfies Fields<indesign.MixedInk>);
const MixedInkGroup = Schema.TaggedStruct('MixedInkGroup', swatchFields);

// --- [STYLES]

const styleFields = { groups: Schema.Array(Schema.String), basedOn: Schema.Array(Specifier.Reference), overrides: Schema.JsonObject } satisfies Fields<indesign.ParagraphStyle | indesign.CharacterStyle | indesign.ObjectStyle | indesign.TableStyle | indesign.CellStyle, 'groups' | 'overrides'>;
const ParagraphStyle = Schema.TaggedStruct('ParagraphStyle', { ...styleFields, nextStyle: Specifier.Reference, ...paragraphFields } satisfies Fields<indesign.ParagraphStyle, 'groups' | 'overrides'>);
const CharacterStyle = Schema.TaggedStruct('CharacterStyle', styleFields);
const ObjectStyle = Schema.TaggedStruct('ObjectStyle', styleFields);
const TableStyle = Schema.TaggedStruct('TableStyle', styleFields);
const CellStyle = Schema.TaggedStruct('CellStyle', styleFields);

// --- [TEXT]

const Story = Schema.TaggedStruct('Story', {
    length: Schema.Int,
    overflows: Schema.Boolean,
    oversetCharacters: Schema.Int,
    textContainers: Schema.Array(
        Specifier.Reference.mapFields(
            Struct.assign({
                parentPage: Schema.OptionFromOptionalKey(Specifier.Reference),
                textFramePreferences: Schema.OptionFromOptionalKey(Schema.Struct({ textColumnCount: Schema.Int } satisfies Fields<indesign.TextFramePreference>)),
                overflows: Schema.Boolean,
                characters: CollectionReference,
            } satisfies Fields<indesign.TextFrame>),
        ),
    ),
    styles: Schema.Array(Schema.String),
} satisfies Fields<indesign.Story, 'oversetCharacters' | 'styles'>);
const Font = Schema.TaggedStruct('Font', {
    ...Specifier.Reference.fields,
    fontFamily: Schema.String,
    status: Schema.String,
    uses: Schema.Array(Schema.String),
    installed: Schema.OptionFromOptionalKey(
        Schema.Struct({
            ...Struct.Record(['fontStyleName', 'postscriptName', 'fullName', 'version', 'fontType'] satisfies readonly (keyof indesign.Font)[], Schema.String),
            location: Schema.String,
            styles: Schema.Array(Schema.String),
            axes: Schema.Struct({ name: Schema.String, value: Schema.Finite }).pipe(Schema.Array, Schema.OptionFromOptionalKey),
            features: Schema.Array(Schema.String),
            ...Struct.Record(['allowOutlines', 'allowPDFEmbedding', 'allowEditableEmbedding', 'restrictedPrinting'] satisfies readonly (keyof indesign.Font)[], Schema.Boolean),
        } satisfies Fields<indesign.Font, 'styles' | 'axes' | 'features'>),
    ),
} satisfies Fields<indesign.Font, 'uses' | 'installed'>);
const Text = Schema.TaggedStruct('Text', {
    parentStory: Specifier.Reference,
    contents: Schema.Json,
    length: Schema.Int,
    appliedParagraphStyle: Specifier.Reference,
    appliedCharacterStyle: Specifier.Reference,
    hasOverrides: Schema.Struct(Struct.Record(['paragraph', 'character'], Schema.Boolean)),
    textStyleRanges: CollectionReference,
    runs: Schema.Array(
        Specifier.Reference.mapFields(
            Struct.assign({
                contents: Schema.Json,
                length: Schema.Int,
                appliedCharacterStyle: Specifier.Reference,
                appliedFont: Specifier.Reference,
                pointSize: Schema.Finite,
                designAxes: Schema.Result(Schema.Array(Schema.Finite), Schema.Defect()),
                opentypeFeatures: Schema.Array(Schema.Json),
                kerningValue: Schema.OptionFromOptionalKey(Schema.Finite),
                appliedConditions: Schema.Array(Specifier.Reference),
                rubyFlag: Schema.Boolean,
                rubyString: Schema.String,
                settings: TextSettings,
                overrides: Schema.JsonObject,
            } satisfies Fields<indesign.TextStyleRange, 'settings' | 'overrides'>),
        ),
    ),
    ...paragraphFields,
} satisfies Fields<indesign.Text, 'hasOverrides' | 'runs'>);

const Table = Schema.TaggedStruct('Table', {
    ...Struct.Record(['bodyRowCount', 'headerRowCount', 'footerRowCount', 'columnCount'] satisfies readonly (keyof indesign.Table)[], Schema.Int),
    appliedTableStyle: Specifier.Reference,
    contents: Schema.Json,
    tableSummary: Schema.OptionFromOptionalKey(Schema.String),
} satisfies Fields<indesign.Table>);

// --- [VIEWS]

const Application = Schema.TaggedStruct('Application', {
    version: Schema.String,
    toolBoxTools: Schema.Struct({ currentTool: Schema.String, currentToolName: Schema.String, currentToolHint: Schema.String, tools: Schema.Array(Schema.String) } satisfies Fields<indesign.ToolBox, 'tools'>),
    panels: Schema.Array(Schema.String),
    documents: Schema.Array(Specifier.Reference.mapFields(Struct.assign(Struct.pick(Document.fields, ['saved', 'modified', 'fullName', 'windows'])))),
    currentDocument: Schema.OptionFromOptionalKey(
        Schema.Struct({
            document: Schema.String,
            window: Schema.OptionFromOptionalKey(Schema.String),
            selection: Schema.Array(Specifier.Reference.mapFields(Struct.assign({ contents: Schema.OptionFromOptionalKey(Schema.Json), parentStory: Schema.OptionFromOptionalKey(Specifier.Reference), hasOverrides: Schema.OptionFromOptionalKey(Text.fields.hasOverrides) }))),
            oversetStories: Document.fields.oversetStories,
            undo: Schema.Struct({ mode: Schema.String, name: Schema.String, history: Schema.Array(Schema.String) }),
        }),
    ),
} satisfies Fields<indesign.Application, 'currentDocument'>);
const FieldResults = Schema.Array(Schema.Struct({ name: Schema.String, value: Schema.Result(Schema.Json, Schema.Defect()) }));
const View = Schema.Union([Application, Document, Page, Spread, MasterSpread, Layer, Link, Story, Text, Table, Font, ParagraphStyle, CharacterStyle, ObjectStyle, TableStyle, CellStyle, Swatch, Color, Tint, Gradient, MixedInk, MixedInkGroup, PreflightProcess]).pipe(Schema.toTaggedUnion('_tag'));
const Inspected = Schema.TaggedUnion({
    Object: { ...Specifier.Reference.fields, view: Schema.OptionFromOptionalKey(View), fields: FieldResults, collections: Schema.Array(CollectionReference.mapFields(Struct.assign({ name: Schema.String }))) },
    Items: { specifier: Schema.String, total: Schema.Int, items: Schema.Array(Specifier.Reference.mapFields(Struct.assign({ fields: FieldResults }))) },
});

interface Slice {
    readonly offset?: number | undefined;
    readonly limit?: number | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const attempt = <A>(object: indesign.InDesignDOMObject<unknown>, field: string, read: () => A) => Effect.try({ try: read, catch: (cause) => ObjectModelError.refused(`${object.toSpecifier()} ${field}`)(cause) });

// --- [COMPUTED_FIELDS]

const extremes = Struct.makeReducer({ top: Number.ReducerMin, left: Number.ReducerMin, bottom: Number.ReducerMax, right: Number.ReducerMax });
const readExtent = (page: indesign.Page) =>
    InDesign.use(({ AnchorPoint, BoundingBoxLimits, CoordinateSpaces: { SPREAD_COORDINATES } }) =>
        attempt(page, 'extent', () => extremes.combineAll(Array.flatMap([AnchorPoint.TOP_LEFT_ANCHOR, AnchorPoint.BOTTOM_RIGHT_ANCHOR], (anchor) => page.resolve([anchor, BoundingBoxLimits.OUTER_STROKE_BOUNDS, SPREAD_COORDINATES], SPREAD_COORDINATES).map(([x, y]) => ({ top: y, left: x, bottom: y, right: x }))))),
    );
const readOversetStories = (document: indesign.Document) =>
    attempt(document, 'oversetStories', () => {
        const { overflows, id } = document.stories.everyItem();
        return Array.filterMap(Array.zip(overflows, id), ([overflowing, story]) => (overflowing ? Result.succeed(document.stories.itemByID(story).toSpecifier()) : Result.failVoid));
    });
const readCurrentDocument = (app: indesign.Application) =>
    Effect.option(InDesign.currentDocument).pipe(
        Effect.flatMap(
            flow(
                Option.map(
                    Effect.fnUntraced(function* (document: indesign.Document) {
                        const [selection, oversetStories] = yield* Effect.all([InDesign.selection, readOversetStories(document)]);
                        const window = Option.liftThrowable(() => app.activeWindow.toSpecifier())();
                        return yield* attempt(document, 'undo', () => ({ document: document.toSpecifier(), window, selection, oversetStories, undo: { mode: app.activeScriptUndoMode, name: document.undoName, history: document.undoHistory } }));
                    }),
                ),
                Effect.transposeOption,
            ),
        ),
    );
const readOverrides = Effect.fnUntraced(function* (object: indesign.InDesignDOMObject<unknown>, base: Record.ReadonlyRecord<string, unknown>, viewFields: Schema.Struct.Fields) {
    const [{ fields }, properties] = yield* Effect.all([InDesign.declaration(object.constructorName), new InDesignObject({ object }).properties()]);
    return Record.filter(properties, (value, name) => Option.exists(Record.get(fields, name), ({ setter }) => Option.isSome(setter)) && !Record.has(viewFields, name) && !Equal.equals(Fields.encode(value), Fields.encode(base[name])));
});
const readBase = Effect.fnUntraced(function* (style: Predicate.Refinement.Out<typeof InDesign.is.Style>) {
    const { app } = yield* InDesign;
    const { basedOn } = style;
    const [address, container] = yield* Effect.all([Specifier.parse(style.toSpecifier()), Specifier.parse(Option.getOrElse(new InDesignObject({ object: style }).document, () => app).toSpecifier())]);
    const siblingNamed = (value: string) => Specifier.make({ steps: [...container.steps, ...Array.map(Array.takeRight(address.steps, 1), ({ kind }) => ({ separator: '/' as const, kind, selector: Specifier.Selector.cases.Key.make({ key: 'name', value }) }))] });
    const base: unknown = Predicate.isString(basedOn) ? yield* InDesign.resolve(siblingNamed(basedOn)) : basedOn;
    return InDesign.is.Object(base) ? yield* new InDesignObject({ object: base }).properties() : {};
});
const readUses = Effect.fnUntraced(function* (face: indesign.Font) {
    const open = Option.toArray(yield* Effect.option(InDesign.currentDocument));
    const searches = yield* Effect.forEach(open, (document) => findChange('Text', { find: { appliedFont: face }, options: { includeFootnotes: true, includeHiddenLayers: true, includeLockedLayersForFind: true, includeLockedStoriesForFind: true, includeMasterPages: true }, targets: [document] }));
    const styles = yield* attempt(face, 'uses', () =>
        open
            .flatMap((document) => [...document.allParagraphStyles, ...document.allCharacterStyles])
            .filter(({ appliedFont, fontStyle }) => {
                const family = Predicate.isString(appliedFont) ? appliedFont : appliedFont?.fontFamily;
                return Predicate.isString(fontStyle) && Predicate.isString(family) && SearchMatcher.default.equivalence(`${family}\t${fontStyle}`, face.name);
            })
            .map((style) => style.toSpecifier()),
    );
    return [...searches.flatMap(({ matches }) => Array.map(matches, Struct.get('specifier'))), ...styles];
});
const compute = ({ offset = 0, limit = globalThis.Number.POSITIVE_INFINITY }: Slice) => {
    const settings = (object: indesign.InDesignDOMObject<unknown>) => Effect.suspend(() => InDesignText.of(object)).pipe(Effect.flatMap((text) => text.settings()));
    return Match.type<indesign.InDesignDOMObject<unknown>>().pipe(
        Match.withReturnType<ReturnType<NonNullable<Parameters<InDesignObject['read']>[1]>>>(),
        Match.when(InDesign.is.Application, (app) => ({
            panels: attempt(app, 'panels', () =>
                Array.flatMapNullishOr(
                    globalThis.Array.from({ length: app.panels.length }, (_, index) => app.panels.item(index)),
                    (panel) => (panel.visible ? panel.name : undefined),
                ),
            ),
            currentDocument: readCurrentDocument(app),
        })),
        Match.when({ constructorName: 'ToolBox' }, () => ({ tools: Effect.map(InDesign.enumerators('UITools'), Array.map(String)) })),
        Match.when(InDesign.is.Document, (document) => ({
            fullName: Effect.flatMap(
                attempt(document, 'saved', () => document.saved),
                (saved) => (saved ? new InDesignObject({ object: document }).filePath('fullName') : Effect.succeedNone),
            ),
            oversetStories: readOversetStories(document),
            links: attempt(document, 'links', () => Record.map(Array.groupBy(document.links.everyItem().status, String), Array.length)),
        })),
        Match.when(InDesign.is.Page, (page) => ({ extent: readExtent(page) })),
        Match.when(InDesign.is.Style, (style) => ({
            groups: Effect.sync(() => new InDesignObject({ object: style }).ancestors().flatMap((above) => (InDesign.is.Named(above) && !InDesign.is.Document(above) ? [above.name] : []))),
            basedOn: Effect.sync(() => new InDesignObject({ object: style }).ancestors('basedOn')),
            overrides: Effect.flatMap(readBase(style), (base) => readOverrides(style, base, ParagraphStyle.fields)),
            settings: settings(style),
        })),
        Match.when(InDesign.is.TextDefault, (text) => ({ settings: settings(text) })),
        Match.when(InDesign.is.Story, (story) => ({
            oversetCharacters: attempt(story, 'oversetCharacters', () => story.length - Number.sumAll(Array.map(story.textContainers, (each) => each.characters.length))),
            styles: attempt(story, 'styles', () => Array.dedupe(Array.map(story.paragraphs.everyItem().appliedParagraphStyle, Struct.get('name')))),
        })),
        Match.when(InDesign.is.Text, (text) => ({
            settings: settings(text),
            hasOverrides: InDesign.use(({ StyleType }) => attempt(text, 'hasOverrides', () => ({ paragraph: text.textHasOverrides(StyleType.PARAGRAPH_STYLE_TYPE), character: text.textHasOverrides(StyleType.CHARACTER_STYLE_TYPE) }))),
            runs: attempt(text, 'runs', () =>
                text.textStyleRanges
                    .everyItem()
                    .getElements()
                    .slice(offset, offset + limit),
            ),
            designAxes: Effect.sync(() => Result.try(() => text.designAxes)),
            overrides: Effect.flatMap(
                attempt(text, 'applied styles', () => ({ ...text.appliedParagraphStyle.properties, ...Record.filter(text.appliedCharacterStyle.properties, (value) => value !== null && value !== '' && !InDesign.isNothing(value)) })),
                (base) => readOverrides(text, base, { ...Text.fields.runs.value.fields, ...Text.fields }),
            ),
        })),
        Match.when(InDesign.is.Font, (face) => ({
            uses: readUses(face),
            installed: InDesign.use(({ FontStatus }) => attempt(face, 'status', () => Option.liftPredicate(face, ({ status }) => status.equals(FontStatus.INSTALLED)))),
            styles: InDesign.use(({ app }) =>
                attempt(face, 'styles', () => {
                    const { fontFamily, fontStyleName } = app.fonts.everyItem();
                    return Array.dedupe(Array.filterMap(Array.zip(fontFamily, fontStyleName), ([family, style]) => (family === face.fontFamily ? Result.succeed(style) : Result.failVoid)));
                }),
            ),
            axes: Effect.sync(Option.liftThrowable(() => Array.zipWith(face.designAxesName, face.designAxesValues, (name, value) => ({ name, value })))),
            features: Effect.flatMap(InDesign.enumerators('OpenTypeFeature'), (features) => attempt(face, 'features', () => features.filter((feature) => face.checkOpenTypeFeature(feature)))),
        })),
        Match.when(InDesign.is.PreflightProcess, (process) => ({ aggregatedResults: Effect.sync(() => PreflightProcess.readIssues(process)) })),
        Match.orElse(() => ({})),
    );
};
const viewOf = Match.type<indesign.InDesignDOMObject<unknown>>().pipe(
    Match.when(InDesign.is.Story, () => Option.some(Story)),
    Match.when(InDesign.is.Text, () => Option.some(Text)),
    Match.orElse(({ constructorName }) => Array.findFirst(View.members, ({ fields }) => fields._tag.schema.literal === constructorName)),
);

// --- [INSPECTION]

const readFields = Effect.fnUntraced(function* (object: indesign.InDesignDOMObject<unknown>, names: readonly string[] | undefined) {
    const { fields } = yield* InDesign.declaration(object.constructorName);
    const view = new InDesignObject({ object });
    const specifier = object.toSpecifier();
    const missing = (names ?? []).filter((name) => !Predicate.hasProperty(object, name));
    yield* missing.length === 0 ? Effect.void : SearchError.from({ _tag: 'Missing' }, `field of ${specifier}`, { query: missing.join(', '), candidates: Record.keys(fields) })();
    const values =
        names === undefined
            ? Record.map(yield* view.properties(), (value) => Result.succeed(value))
            : Record.fromIterableWith(names, (name) => {
                  const refusal = ObjectModelError.refused(`${specifier} ${name}`);
                  return [name, Option.match(view.crashReason(name, 'read'), { onSome: (reason) => Result.fail(refusal(reason)), onNone: () => Result.try({ try: (): unknown => Reflect.get(object, name), catch: refusal }) })];
              });
    return yield* Effect.forEach(Record.toEntries<string, Result.Result<unknown, ObjectModelError>>(values), ([name, value]) =>
        Effect.fromResult(value).pipe(
            Effect.flatMap((each) => (Predicate.isPromise(each) ? Effect.map(view.filePath(name), Option.getOrNull) : Effect.succeed(each ?? null))),
            Effect.result,
            Effect.map((each) => ({ name, value: each })),
        ),
    );
});
const inspectObject = Effect.fnUntraced(function* (inspectedObject: indesign.InDesignDOMObject<unknown>, fields: readonly string[] | undefined, slice: Slice) {
    const content = InDesign.is.TextFrame(inspectedObject) ? inspectedObject.texts.item(0) : inspectedObject;
    const object = new InDesignObject({ object: content });
    const [reference, { fields: declaredFields }, view] = yield* Effect.all([
        new InDesignObject({ object: inspectedObject }).reference,
        InDesign.declaration(inspectedObject.constructorName),
        viewOf(content).pipe(
            Option.map((schema) => object.read(schema, compute(slice))),
            Effect.transposeOption,
        ),
    ]);
    const collectionNames = Option.as(view, Record.keys(Record.filter(declaredFields, ({ collection }, name) => Option.isSome(collection) && Predicate.hasProperty(inspectedObject, name))));
    const [collections, scalars] = Array.partition(yield* readFields(inspectedObject, fields ?? Option.getOrUndefined(collectionNames)), ({ name, value }) =>
        Result.isSuccess(value) && InDesign.is.Collection(value.success) ? Result.succeed({ name, ...Fields.collectionReference(value.success) }) : Result.fail({ name, value }),
    );
    return Inspected.cases.Object.make({ ...reference, view, fields: yield* Fields.read(Inspected.cases.Object.fields.fields, reference.specifier, () => scalars), collections });
});
const read = Effect.fn('InDesignInspection.read')(function* (target: Specifier, { fields, offset = 0, limit = globalThis.Number.POSITIVE_INFINITY }: Slice & { readonly fields?: readonly string[] | undefined } = {}) {
    const members = yield* InDesign.resolveAll(target);
    const [first, ...others] = members;
    const items = Effect.forEach(members.slice(offset, offset + limit), (item) => Effect.zipWith(new InDesignObject({ object: item }).reference, readFields(item, fields ?? []).pipe(Effect.bindTo('fields')), Struct.assign));
    return yield* first !== undefined && others.length === 0 && !target.isCollection ? inspectObject(first, fields, { offset, limit }) : Effect.flatMap(items, (references) => Fields.read(Inspected.cases.Items, target.path, () => ({ _tag: 'Items', specifier: target.path, total: members.length, items: references })));
});

const InDesignInspection = Object.assign(Inspected, { read });

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignInspection };
