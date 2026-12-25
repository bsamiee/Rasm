import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { SearchMatcher } from '@rasm/search/matcher';
import type { Application, CellStyle, CharacterStyle, Document, FindChangeTextOption, FindTextPreference, Font, InDesignDOMObject, MasterSpread, ObjectStyle, Page, ParagraphStyle, Spread, TableStyle, Text, TextFrame, TextPath, TextStyleRange } from 'adobe:indesign';
import { Array, Effect, Equal, Function, Match, Number, Option, Predicate, Record, Result, type Schema, Struct } from 'effect';
import { InDesign } from '#/application';
import { FindChange } from '#/find-change';
import { Inspection } from '#/inspection/views';
import { PreflightProcess } from '#/preflight';
import { Properties } from '#/properties';
import { TextSettings } from '#/text/settings';

// --- [TYPES] ---------------------------------------------------------------------------

const view = Inspection.cases.Object.fields.view.from.schema;

// --- [OPERATIONS] ----------------------------------------------------------------------

const extremes = Struct.makeReducer({ top: Number.ReducerMin, left: Number.ReducerMin, bottom: Number.ReducerMax, right: Number.ReducerMax });
const extent = Effect.fn('extent')(function* (page: Page) {
    const { AnchorPoint, BoundingBoxLimits, CoordinateSpaces } = yield* InDesign;
    const space = CoordinateSpaces.SPREAD_COORDINATES;
    return yield* Effect.try({
        try: () => view.cases.Page.fields.extent.make(extremes.combineAll(Array.flatMap([AnchorPoint.TOP_LEFT_ANCHOR, AnchorPoint.BOTTOM_RIGHT_ANCHOR], (anchor) => page.resolve([anchor, BoundingBoxLimits.OUTER_STROKE_BOUNDS, space], space).map(([x, y]) => ({ top: y, left: x, bottom: y, right: x }))))),
        catch: ObjectModelError.refused(`extent of ${page.toSpecifier()}`),
    });
});
const readFullName = (document: Document) => Effect.flatMap(Effect.try({ try: () => document.saved, catch: ObjectModelError.refused(`saved of ${document.toSpecifier()}`) }), (saved) => (saved ? Properties.file(document, 'fullName') : Effect.succeedNone));
const overset = ({ stories }: Document): readonly string[] => Array.filterMap(Array.zip(stories.everyItem().overflows, stories.everyItem().id), ([overflows, id]) => (overflows ? Result.succeed(stories.itemByID(id).toSpecifier()) : Result.failVoid));
const overrides = (text: Pick<Text, 'textHasOverrides' | 'toSpecifier'>) =>
    InDesign.use(({ StyleType }) => Effect.try({ try: () => ({ paragraph: text.textHasOverrides(StyleType.PARAGRAPH_STYLE_TYPE), character: text.textHasOverrides(StyleType.CHARACTER_STYLE_TYPE) }), catch: ObjectModelError.refused(`overrides of ${text.toSpecifier()}`) }));
const readDiffering = Effect.fnUntraced(function* (object: InDesignDOMObject<unknown>, held: Record.ReadonlyRecord<string, unknown>, { base, except }: { readonly base: Record.ReadonlyRecord<string, unknown>; readonly except: Schema.Struct.Fields }) {
    const { fields } = (yield* InDesign).declaration(object.constructorName);
    return Record.filter(held, (value, name) => Option.exists(Record.get(fields, name), Struct.get('settable')) && !Record.has(except, name) && !Equal.equals(Properties.encoded(value), Properties.encoded(base[name])));
});
const readings = Effect.fn('readings')(function* (found: InDesignDOMObject<unknown>, wanted: Option.Option<readonly string[]>) {
    const { declaration } = yield* InDesign;
    yield* Array.match(
        Option.getOrElse(wanted, Array.empty<string>).filter((name) => !Predicate.hasProperty(found, name)),
        { onEmpty: () => Effect.void, onNonEmpty: (missing) => SearchError.of({ subject: `field of ${found.toSpecifier()}`, query: Option.some(missing.join(', ')), candidates: Record.keys(declaration(found.constructorName).fields) }) },
    );
    const held = yield* Option.match(wanted, {
        onNone: () => Properties.all(found).pipe(Effect.map(Record.collect((name, value): readonly [string, Result.Result<unknown, ObjectModelError>] => [name, Result.succeed(value)]))),
        onSome: (names) =>
            Effect.sync(() =>
                Array.map(names, (name): readonly [string, Result.Result<unknown, ObjectModelError>] => {
                    const refused = ObjectModelError.refused(`${found.toSpecifier()} ${name}`);
                    return [name, Option.match(Properties.unavailable(found, name, 'read'), { onSome: (reason) => Result.fail(refused(reason)), onNone: () => Result.try({ try: (): unknown => Reflect.get(found, name), catch: refused }) })];
                }),
            ),
    });
    return yield* Effect.forEach(held, ([name, value]) =>
        Effect.fromResult(value).pipe(
            Effect.flatMap((each) => (Predicate.isPromise(each) ? Effect.map(Properties.file(found, name), Option.getOrNull) : Effect.succeed(each ?? null))),
            Effect.result,
            Effect.map((each) => ({ name, value: each })),
        ),
    );
});
const inspect = Effect.fn('inspect')(function* ({ target, fields, slice }: { readonly target: Specifier; readonly fields: Option.Option<readonly string[]>; readonly slice: { readonly of: <A>(items: readonly A[]) => readonly A[] } }) {
    const [found, host] = yield* Effect.all([InDesign.resolve(target), InDesign]);
    const { cases } = view;
    return yield* InDesign.isDomObject(found)
        ? Effect.gen(function* () {
              const shown = yield* Match.value(found).pipe(
                  Match.when(
                      InDesign.isApplication,
                      Effect.fnUntraced(function* (app: Application) {
                          const opened = yield* Effect.option(InDesign.current);
                          const documents = yield* Effect.forEach(app.documents.everyItem().getElements(), (document) => readFullName(document).pipe(Effect.bindTo('fullName'), Effect.map(Struct.assign({ document }))));
                          const window = Option.liftThrowable(() => app.activeWindow.toSpecifier())();
                          const selected = yield* Effect.try({ try: () => (app.windows.length === 0 ? [] : app.selection), catch: ObjectModelError.refused('selection') });
                          const selection = yield* Effect.forEach(
                              selected,
                              Effect.fnUntraced(function* (item) {
                                  const overridden = yield* Option.liftPredicate(item, InDesign.isOverridable).pipe(Option.map(overrides), Effect.transposeOption);
                                  return yield* Effect.try({
                                      try: () => ({ ...InDesign.referenceUnsafe(item), contents: Predicate.hasProperty(item, 'contents') ? Option.some<unknown>(item.contents) : Option.none(), parentStory: Option.map(Option.liftPredicate(item, InDesign.isStoried), Struct.get('parentStory')), overrides: overridden }),
                                      catch: ObjectModelError.refused('selection'),
                                  });
                              }),
                          );
                          const panels = Array.getSomes(Array.makeBy(app.panels.length, (index) => Option.fromUndefinedOr(app.panels.item(index)).pipe(Option.filter(Struct.get('visible')), Option.map(Struct.get('name')))));
                          return yield* Properties.pick(cases.Application, app, () => ({
                              toolBoxTools: { ...Properties.picked(cases.Application.fields.toolBoxTools, app.toolBoxTools), tools: Array.map(host.members('UITools'), (tool) => tool.toString()) },
                              panels,
                              documents: Array.map(documents, ({ document, fullName }) => ({ ...Properties.picked(cases.Application.fields.documents.value, document, ['fullName']), fullName })),
                              current: Option.map(opened, (document) => ({ document: document.toSpecifier(), window, selection, overset: overset(document), undo: { mode: app.activeScriptUndoMode, name: document.undoName, history: document.undoHistory } })),
                          }));
                      }),
                  ),
                  Match.when(
                      InDesign.isDocument,
                      Effect.fnUntraced(function* (document: Document) {
                          const [fullName, settings] = yield* Effect.all([readFullName(document), TextSettings.read(document.textDefaults)]);
                          return yield* Properties.pick(cases.Document, document, () => ({
                              fullName,
                              overset: overset(document),
                              links: Record.map(Array.groupBy(document.links.everyItem().status, globalThis.String), Array.length),
                              textDefaults: { ...Properties.picked(cases.Document.fields.textDefaults, document.textDefaults, ['settings']), settings },
                          }));
                      }),
                  ),
                  Match.when(InDesign.isPage, (page) => Effect.flatMap(extent(page), (bounds) => Properties.pick(cases.Page, page, Function.constant({ extent: bounds })))),
                  Match.whenOr(
                      InDesign.isSpread,
                      InDesign.isMasterSpread,
                      Effect.fnUntraced(function* (spread: Spread | MasterSpread) {
                          const pages = yield* Effect.forEach(spread.pages.everyItem().getElements(), (page) => extent(page).pipe(Effect.bindTo('extent'), Effect.map(Struct.assign({ page }))));
                          return yield* Properties.pick(view, spread, () => ({ pages: Array.map(pages, ({ page, extent: bounds }) => ({ ...Properties.picked(cases.Spread.fields.pages.value, page, ['extent']), extent: bounds })) }));
                      }),
                  ),
                  Match.when(
                      InDesign.isStyle,
                      Effect.fnUntraced(function* (style: ParagraphStyle | CharacterStyle | ObjectStyle | TableStyle | CellStyle) {
                          const ancestors = InDesign.ancestors(style.parent);
                          const held = yield* Properties.all(style);
                          const { basedOn } = held;
                          const container = Option.getOrElse(Array.findFirst(ancestors, InDesign.isDocument), (): Application => host.app);
                          const [own, above] = yield* Effect.all([Specifier.parse(style.toSpecifier()), Specifier.parse(container.toSpecifier())]);
                          const base: unknown = Predicate.isString(basedOn)
                              ? yield* InDesign.resolve(Specifier.make({ steps: [...above.steps, ...Array.map(Array.takeRight(own.steps, 1), ({ kind }) => ({ separator: '/' as const, kind, selector: Specifier.Selector.cases.Key.make({ key: 'name', value: basedOn }) }))] }))
                              : basedOn;
                          const differing = yield* readDiffering(style, held, { base: InDesign.isDomObject(base) ? yield* Properties.all(base) : Record.empty<string, unknown>(), except: cases.ParagraphStyle.fields });
                          const settings = yield* Option.liftPredicate(style, InDesign.isParagraphStyle).pipe(Option.map(TextSettings.read), Effect.transposeOption);
                          return yield* Properties.pick(view, style, () => ({ group: Array.filterMap(ancestors, (ancestor) => (InDesign.isNamed(ancestor) && !InDesign.isDocument(ancestor) ? Result.succeed(ancestor.name) : Result.failVoid)), basedOn: InDesign.ancestors(basedOn, 'basedOn'), differing, settings }));
                      }),
                  ),
                  Match.when(InDesign.isStory, (story) => Properties.pick(cases.Story, story, () => ({ overset: story.length - Number.sumAll(Array.map(story.textContainers, (each) => each.characters.length)), styles: Array.dedupe(Array.map(story.paragraphs.everyItem().appliedParagraphStyle, Struct.get('name'))) }))),
                  Match.whenOr(
                      InDesign.isText,
                      InDesign.isTextFrame,
                      Effect.fnUntraced(function* (source: Text | TextFrame | TextPath) {
                          const text = InDesign.isTextFrame(source) ? source.texts.item(0) : source;
                          const [overridden, settings] = yield* Effect.all([overrides(text), TextSettings.read(text)]);
                          const run = cases.Text.fields.runs.value;
                          const runs = yield* Effect.forEach(
                              slice.of(text.textStyleRanges.everyItem().getElements()),
                              Effect.fnUntraced(function* (range: TextStyleRange) {
                                  const refused = ObjectModelError.refused(range.toSpecifier());
                                  const [held, base] = yield* Effect.all([
                                      Properties.all(range),
                                      Effect.try({ try: () => ({ ...range.appliedParagraphStyle.properties, ...Record.filter(range.appliedCharacterStyle.properties, (value) => value !== null && value !== '' && !InDesign.isNothing(value)) }), catch: refused }),
                                  ]);
                                  const [own, styled] = yield* Effect.all([readDiffering(range, held, { base, except: { ...run.fields, ...cases.Text.fields } }), TextSettings.read(range)]);
                                  return yield* Effect.try({ try: () => ({ ...Properties.picked(run, range, ['designAxes', 'settings', 'differing']), designAxes: Result.try(() => range.designAxes), settings: styled, differing: own }), catch: refused });
                              }),
                          );
                          return yield* Properties.pick(cases.Text, text, () => ({ overrides: overridden, runs, settings }));
                      }),
                  ),
                  Match.when(
                      InDesign.isFont,
                      Effect.fnUntraced(function* (face: Font) {
                          const open = Option.toArray(yield* Effect.option(InDesign.current));
                          const searched = yield* Effect.forEach(open, (document) =>
                              FindChange.run(
                                  {
                                      mode: 'Text',
                                      find: Option.some({ appliedFont: face } satisfies Partial<FindTextPreference>),
                                      options: Option.some({ includeFootnotes: true, includeHiddenLayers: true, includeLockedLayersForFind: true, includeLockedStoriesForFind: true, includeMasterPages: true } satisfies Partial<FindChangeTextOption>),
                                      change: Option.none(),
                                  },
                                  [document],
                              ),
                          );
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
                          const installed = yield* Effect.try({
                              try: () => {
                                  const every = host.app.fonts.everyItem();
                                  return {
                                      ...Properties.picked(cases.Font.fields.installed, face, ['styles', 'axes', 'features']),
                                      styles: Array.dedupe(Array.filterMap(Array.zip(every.fontFamily, every.fontStyleName), ([family, named]) => (family === face.fontFamily ? Result.succeed(named) : Result.failVoid))),
                                      axes: Option.liftThrowable(() => Array.zip(face.designAxesName, face.designAxesValues).map(([name, value]) => ({ name, value })))(),
                                      features: Array.filterMap(host.members('OpenTypeFeature'), (feature) => (face.checkOpenTypeFeature(feature) ? Result.succeed(feature.toString()) : Result.failVoid)),
                                  };
                              },
                              catch: ObjectModelError.refused(`styles and features of ${face.name}`),
                          }).pipe(Effect.when(Effect.sync(() => face.status.equals(host.FontStatus.INSTALLED))));
                          return yield* Properties.pick(cases.Font, face, () => ({ uses: [...Array.flatMap(searched, ({ matches }) => Array.map(matches, Struct.get('specifier'))), ...styled], installed }));
                      }),
                  ),
                  Match.when(InDesign.isPreflightProcess, (process) => Properties.pick(PreflightProcess, process, () => ({ aggregatedResults: PreflightProcess.aggregated(process) }))),
                  Match.when(
                      (value: unknown): value is InDesignDOMObject<unknown> => InDesign.isDomObject(value) && Array.contains(Struct.keys(cases), value.constructorName),
                      (object) => Properties.pick(view, object),
                  ),
                  Match.option,
                  Effect.transposeOption,
              );
              const entries = yield* readings(
                  found,
                  Option.orElse(fields, () => Option.as(shown, Record.keys(Record.filter(host.declaration(found.constructorName).fields, ({ collection }, name) => Option.isSome(collection) && Predicate.hasProperty(found, name))))),
              );
              const [collections, scalars] = Array.partition(
                  entries,
                  Match.type<(typeof entries)[number]>().pipe(
                      Match.when({ value: { _tag: 'Success', success: InDesign.isCollection } }, ({ name, value }) => ({ name, ...InDesign.collect(value.success) })),
                      Match.result,
                  ),
              );
              return Inspection.cases.Object.make({ ...(yield* InDesign.reference(found)), view: shown, fields: yield* Properties.read(Inspection.cases.Object.fields.fields, found.toSpecifier(), () => scalars), collections });
          })
        : Effect.forEach(slice.of(found), (item) => Effect.zipWith(InDesign.reference(item), readings(item, Option.orElseSome(fields, Array.empty)).pipe(Effect.bindTo('fields')), Struct.assign)).pipe(
              Effect.flatMap((items) => Properties.read(Inspection.cases.Items, target.path, () => ({ _tag: 'Items', specifier: target.path, total: found.length, items }))),
          );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspect };
