import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { SearchMatcher } from '@rasm/search/matcher';
import type { Application, CellStyle, CharacterStyle, Document, Font, InDesignDOMObject, MasterSpread, ObjectStyle, Page, ParagraphStyle, Spread, TableStyle, Text, TextFrame, TextPath, TextStyleRange } from 'adobe:indesign';
import { Array, Effect, Equal, Function, Match, Number, Option, Predicate, Record, Result, type Schema, Struct } from 'effect';
import { InDesign } from '#/application';
import { Fields } from '#/fields';
import { findChange } from '#/find-change';
import { Inspection } from '#/inspection';
import { InDesignObject } from '#/object';
import { PreflightProcess } from '#/preflight-process';
import { InDesignText } from '#/text';

// --- [TYPES] ---------------------------------------------------------------------------

const View = Inspection.cases.Object.fields.view.from.schema;

// --- [OPERATIONS] ----------------------------------------------------------------------

const extremes = Struct.makeReducer({ top: Number.ReducerMin, left: Number.ReducerMin, bottom: Number.ReducerMax, right: Number.ReducerMax });
const extent = Effect.fn('extent')(function* (page: Page) {
    const { AnchorPoint, BoundingBoxLimits, CoordinateSpaces } = yield* InDesign;
    const space = CoordinateSpaces.SPREAD_COORDINATES;
    return yield* Effect.try({
        try: () => View.cases.Page.fields.extent.make(extremes.combineAll(Array.flatMap([AnchorPoint.TOP_LEFT_ANCHOR, AnchorPoint.BOTTOM_RIGHT_ANCHOR], (anchor) => page.resolve([anchor, BoundingBoxLimits.OUTER_STROKE_BOUNDS, space], space).map(([x, y]) => ({ top: y, left: x, bottom: y, right: x }))))),
        catch: ObjectModelError.refused(`extent of ${page.toSpecifier()}`),
    });
});
const readFullName = (document: Document) => Effect.flatMap(Effect.try({ try: () => document.saved, catch: ObjectModelError.refused(`saved of ${document.toSpecifier()}`) }), (saved) => (saved ? new InDesignObject({ object: document }).filePath('fullName') : Effect.succeedNone));
const overset = ({ stories }: Document): readonly string[] => Array.filterMap(Array.zip(stories.everyItem().overflows, stories.everyItem().id), ([overflows, id]) => (overflows ? Result.succeed(stories.itemByID(id).toSpecifier()) : Result.failVoid));
const overrides = (text: Pick<Text, 'textHasOverrides' | 'toSpecifier'>) =>
    InDesign.use(({ StyleType }) => Effect.try({ try: () => ({ paragraph: text.textHasOverrides(StyleType.PARAGRAPH_STYLE_TYPE), character: text.textHasOverrides(StyleType.CHARACTER_STYLE_TYPE) }), catch: ObjectModelError.refused(`overrides of ${text.toSpecifier()}`) }));
const readDiffering = Effect.fnUntraced(function* (object: InDesignDOMObject<unknown>, held: Record.ReadonlyRecord<string, unknown>, { base, except }: { readonly base: Record.ReadonlyRecord<string, unknown>; readonly except: Schema.Struct.Fields }) {
    const { fields } = yield* InDesign.declaration(object.constructorName);
    return Record.filter(held, (value, name) => Option.exists(Record.get(fields, name), ({ setter }) => Option.isSome(setter)) && !Record.has(except, name) && !Equal.equals(Fields.encoded(value), Fields.encoded(base[name])));
});
const readings = Effect.fn('readings')(function* (found: InDesignDOMObject<unknown>, wanted: readonly string[] | undefined) {
    const { fields } = yield* InDesign.declaration(found.constructorName);
    const view = new InDesignObject({ object: found });
    const specifier = found.toSpecifier();
    const missing = (wanted ?? []).filter((name) => !Predicate.hasProperty(found, name));
    yield* missing.length === 0 ? Effect.void : SearchError.from({ _tag: 'Missing' }, `field of ${specifier}`, { query: missing.join(', '), candidates: Record.keys(fields) })();
    const held =
        wanted === undefined
            ? Record.map(yield* view.properties(), (value) => Result.succeed(value))
            : Record.fromIterableWith(wanted, (name) => {
                  const refused = ObjectModelError.refused(`${specifier} ${name}`);
                  return [name, Option.match(view.unavailable(name, 'read'), { onSome: (reason) => Result.fail(refused(reason)), onNone: () => Result.try({ try: (): unknown => Reflect.get(found, name), catch: refused }) })];
              });
    return yield* Effect.forEach(Record.toEntries<string, Result.Result<unknown, ObjectModelError>>(held), ([name, value]) =>
        Effect.fromResult(value).pipe(
            Effect.flatMap((each) => (Predicate.isPromise(each) ? Effect.map(view.filePath(name), Option.getOrNull) : Effect.succeed(each ?? null))),
            Effect.result,
            Effect.map((each) => ({ name, value: each })),
        ),
    );
});
const inspect = Effect.fn('inspect')(function* (target: Specifier, { fields, offset = 0, limit = globalThis.Number.POSITIVE_INFINITY }: { readonly fields?: readonly string[] | undefined; readonly offset?: number | undefined; readonly limit?: number | undefined } = {}) {
    const [members, host] = yield* Effect.all([InDesign.resolveAll(target), InDesign]);
    const [found, ...others] = members;
    const { cases } = View;
    return yield* found !== undefined && others.length === 0 && !target.isCollection
        ? Effect.gen(function* () {
              const shown = yield* Match.value(found).pipe(
                  Match.when(
                      InDesign.is.Application,
                      Effect.fnUntraced(function* (app: Application) {
                          const opened = yield* Effect.option(InDesign.currentDocument);
                          const documents = yield* Effect.forEach(app.documents.everyItem().getElements(), (document) => readFullName(document).pipe(Effect.bindTo('fullName'), Effect.map(Struct.assign({ document }))));
                          const window = Option.liftThrowable(() => app.activeWindow.toSpecifier())();
                          const selected = yield* Effect.try({ try: () => (app.windows.length === 0 ? [] : app.selection), catch: ObjectModelError.refused('selection') });
                          const selection = yield* Effect.forEach(
                              selected,
                              Effect.fnUntraced(function* (item) {
                                  const overridden = yield* Option.liftPredicate(item, InDesign.is.Overridable).pipe(Option.map(overrides), Effect.transposeOption);
                                  return yield* Effect.try({
                                      try: () => ({ ...Fields.reference(item), contents: Predicate.hasProperty(item, 'contents') ? Option.some<unknown>(item.contents) : Option.none(), parentStory: Option.map(Option.liftPredicate(item, InDesign.is.Storied), Struct.get('parentStory')), overrides: overridden }),
                                      catch: ObjectModelError.refused('selection'),
                                  });
                              }),
                          );
                          const toolNames = yield* InDesign.enumerators('UITools');
                          const panels = Array.getSomes(Array.makeBy(app.panels.length, (index) => Option.fromUndefinedOr(app.panels.item(index)).pipe(Option.filter(Struct.get('visible')), Option.map(Struct.get('name')))));
                          return yield* new InDesignObject({ object: app }).read(cases.Application, () => ({
                              toolBoxTools: { ...Fields.pick(cases.Application.fields.toolBoxTools, app.toolBoxTools), tools: Array.map(toolNames, (tool) => tool.toString()) },
                              panels,
                              documents: Array.map(documents, ({ document, fullName }) => ({ ...Fields.pick(cases.Application.fields.documents.value, document, ['fullName']), fullName })),
                              current: Option.map(opened, (document) => ({ document: document.toSpecifier(), window, selection, overset: overset(document), undo: { mode: app.activeScriptUndoMode, name: document.undoName, history: document.undoHistory } })),
                          }));
                      }),
                  ),
                  Match.when(
                      InDesign.is.Document,
                      Effect.fnUntraced(function* (document: Document) {
                          const [fullName, settings] = yield* Effect.all([readFullName(document), new InDesignText({ text: document.textDefaults }).settings()]);
                          return yield* new InDesignObject({ object: document }).read(cases.Document, () => ({
                              fullName,
                              overset: overset(document),
                              links: Record.map(Array.groupBy(document.links.everyItem().status, globalThis.String), Array.length),
                              textDefaults: { ...Fields.pick(cases.Document.fields.textDefaults, document.textDefaults, ['settings']), settings },
                          }));
                      }),
                  ),
                  Match.when(InDesign.is.Page, (page) => Effect.flatMap(extent(page), (bounds) => new InDesignObject({ object: page }).read(cases.Page, Function.constant({ extent: bounds })))),
                  Match.whenOr(
                      InDesign.is.Spread,
                      InDesign.is.MasterSpread,
                      Effect.fnUntraced(function* (spread: Spread | MasterSpread) {
                          const pages = yield* Effect.forEach(spread.pages.everyItem().getElements(), (page) => extent(page).pipe(Effect.bindTo('extent'), Effect.map(Struct.assign({ page }))));
                          return yield* new InDesignObject({ object: spread }).read(View, () => ({ pages: Array.map(pages, ({ page, extent: bounds }) => ({ ...Fields.pick(cases.Spread.fields.pages.value, page, ['extent']), extent: bounds })) }));
                      }),
                  ),
                  Match.when(
                      InDesign.is.Style,
                      Effect.fnUntraced(function* (style: ParagraphStyle | CharacterStyle | ObjectStyle | TableStyle | CellStyle) {
                          const object = new InDesignObject({ object: style });
                          const ancestors = object.ancestors();
                          const held = yield* object.properties();
                          const { basedOn } = held;
                          const container = Option.getOrElse(Array.findFirst(ancestors, InDesign.is.Document), (): Application => host.app);
                          const [own, above] = yield* Effect.all([Specifier.parse(style.toSpecifier()), Specifier.parse(container.toSpecifier())]);
                          const base: unknown = Predicate.isString(basedOn)
                              ? yield* InDesign.resolve(Specifier.make({ steps: [...above.steps, ...Array.map(Array.takeRight(own.steps, 1), ({ kind }) => ({ separator: '/' as const, kind, selector: Specifier.Selector.cases.Key.make({ key: 'name', value: basedOn }) }))] }))
                              : basedOn;
                          const differing = yield* readDiffering(style, held, { base: InDesign.is.Object(base) ? yield* new InDesignObject({ object: base }).properties() : Record.empty<string, unknown>(), except: cases.ParagraphStyle.fields });
                          const settings = yield* Option.liftPredicate(style, InDesign.is.ParagraphStyle).pipe(
                              Option.map((each) => new InDesignText({ text: each }).settings()),
                              Effect.transposeOption,
                          );
                          return yield* object.read(View, () => ({ group: Array.filterMap(ancestors, (ancestor) => (InDesign.is.Named(ancestor) && !InDesign.is.Document(ancestor) ? Result.succeed(ancestor.name) : Result.failVoid)), basedOn: object.ancestors('basedOn'), differing, settings }));
                      }),
                  ),
                  Match.when(InDesign.is.Story, (story) =>
                      new InDesignObject({ object: story }).read(cases.Story, () => ({ overset: story.length - Number.sumAll(Array.map(story.textContainers, (each) => each.characters.length)), styles: Array.dedupe(Array.map(story.paragraphs.everyItem().appliedParagraphStyle, Struct.get('name'))) })),
                  ),
                  Match.whenOr(
                      InDesign.is.Text,
                      InDesign.is.TextFrame,
                      Effect.fnUntraced(function* (source: Text | TextFrame | TextPath) {
                          const text = InDesign.is.TextFrame(source) ? source.texts.item(0) : source;
                          const [overridden, settings] = yield* Effect.all([overrides(text), new InDesignText({ text }).settings()]);
                          const run = cases.Text.fields.runs.value;
                          const runs = yield* Effect.forEach(
                              text.textStyleRanges
                                  .everyItem()
                                  .getElements()
                                  .slice(offset, offset + limit),
                              Effect.fnUntraced(function* (range: TextStyleRange) {
                                  const refused = ObjectModelError.refused(range.toSpecifier());
                                  const [held, base] = yield* Effect.all([
                                      new InDesignObject({ object: range }).properties(),
                                      Effect.try({ try: () => ({ ...range.appliedParagraphStyle.properties, ...Record.filter(range.appliedCharacterStyle.properties, (value) => value !== null && value !== '' && !InDesign.isNothing(value)) }), catch: refused }),
                                  ]);
                                  const [own, styled] = yield* Effect.all([readDiffering(range, held, { base, except: { ...run.fields, ...cases.Text.fields } }), new InDesignText({ text: range }).settings()]);
                                  return yield* Effect.try({ try: () => ({ ...Fields.pick(run, range, ['designAxes', 'settings', 'differing']), designAxes: Result.try(() => range.designAxes), settings: styled, differing: own }), catch: refused });
                              }),
                          );
                          return yield* new InDesignObject({ object: text }).read(cases.Text, () => ({ overrides: overridden, runs, settings }));
                      }),
                  ),
                  Match.when(
                      InDesign.is.Font,
                      Effect.fnUntraced(function* (face: Font) {
                          const open = Option.toArray(yield* Effect.option(InDesign.currentDocument));
                          const searched = yield* Effect.forEach(open, (document) => findChange('Text', { find: { appliedFont: face }, options: { includeFootnotes: true, includeHiddenLayers: true, includeLockedLayersForFind: true, includeLockedStoriesForFind: true, includeMasterPages: true }, within: [document] }));
                          const styled = yield* Effect.try({
                              try: () =>
                                  Array.flatMap(open, (document) =>
                                      [...document.allParagraphStyles, ...document.allCharacterStyles].flatMap((style) => {
                                          const { appliedFont, fontStyle } = style;
                                          const family = Predicate.isString(appliedFont) ? appliedFont : appliedFont?.fontFamily;
                                          return Predicate.isString(fontStyle) && Predicate.isString(family) && SearchMatcher.default.equivalence(`${family}\t${fontStyle}`, face.name) ? [style.toSpecifier()] : [];
                                      }),
                                  ),
                              catch: ObjectModelError.refused(`uses of ${face.name}`),
                          });
                          const openTypeFeatures = yield* InDesign.enumerators('OpenTypeFeature');
                          const installed = yield* Effect.try({
                              try: () => {
                                  const every = host.app.fonts.everyItem();
                                  return {
                                      ...Fields.pick(cases.Font.fields.installed, face, ['styles', 'axes', 'features']),
                                      styles: Array.dedupe(Array.filterMap(Array.zip(every.fontFamily, every.fontStyleName), ([family, named]) => (family === face.fontFamily ? Result.succeed(named) : Result.failVoid))),
                                      axes: Option.liftThrowable(() => Array.zip(face.designAxesName, face.designAxesValues).map(([name, value]) => ({ name, value })))(),
                                      features: Array.filterMap(openTypeFeatures, (feature) => (face.checkOpenTypeFeature(feature) ? Result.succeed(feature.toString()) : Result.failVoid)),
                                  };
                              },
                              catch: ObjectModelError.refused(`styles and features of ${face.name}`),
                          }).pipe(Effect.when(Effect.sync(() => face.status.equals(host.FontStatus.INSTALLED))));
                          return yield* new InDesignObject({ object: face }).read(cases.Font, () => ({ uses: [...Array.flatMap(searched, ({ matches }) => Array.map(matches, Struct.get('specifier'))), ...styled], installed }));
                      }),
                  ),
                  Match.when(InDesign.is.PreflightProcess, (process) => new InDesignObject({ object: process }).read(PreflightProcess, () => ({ aggregatedResults: PreflightProcess.aggregated(process) }))),
                  Match.when(
                      (value: unknown): value is InDesignDOMObject<unknown> => InDesign.is.Object(value) && Array.contains(Struct.keys(cases), value.constructorName),
                      (object) => new InDesignObject({ object }).read(View),
                  ),
                  Match.option,
                  Effect.transposeOption,
              );
              const { fields: declared } = yield* InDesign.declaration(found.constructorName);
              const collected = Option.as(shown, Record.keys(Record.filter(declared, ({ collection }, name) => Option.isSome(collection) && Predicate.hasProperty(found, name))));
              const entries = yield* readings(found, fields ?? Option.getOrUndefined(collected));
              const [collections, scalars] = Array.partition(
                  entries,
                  Match.type<(typeof entries)[number]>().pipe(
                      Match.when({ value: { _tag: 'Success', success: InDesign.is.Collection } }, ({ name, value }) => ({ name, ...Fields.collection(value.success) })),
                      Match.result,
                  ),
              );
              return Inspection.cases.Object.make({ ...(yield* new InDesignObject({ object: found }).reference), view: shown, fields: yield* Fields.read(Inspection.cases.Object.fields.fields, found.toSpecifier(), () => scalars), collections });
          })
        : Effect.forEach(members.slice(offset, offset + limit), (item) => Effect.zipWith(new InDesignObject({ object: item }).reference, readings(item, fields ?? []).pipe(Effect.bindTo('fields')), Struct.assign)).pipe(
              Effect.flatMap((items) => Fields.read(Inspection.cases.Items, target.path, () => ({ _tag: 'Items', specifier: target.path, total: members.length, items }))),
          );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspect };
