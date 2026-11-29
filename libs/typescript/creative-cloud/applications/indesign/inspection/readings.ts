import { Unmatched } from '@rasm/search/unmatched';
import { HostError } from '@rasm/object-model/host-object';
import type { Application, Document, InDesignDOMObject, MasterSpread, Spread, Text, TextFrame, TextPath, TextStyleRange } from 'adobe:indesign';
import { Array, Effect, Function, Match, Option, Predicate, Record, Result, Struct } from 'effect';
import { Document as DocumentRecord, Page as PageRecord, Spread as SpreadRecord } from '#/document/records.shared';
import { extent } from '#/document/extent';
import { overset, oversetCharacters } from '#/document/overset';
import { Application as ApplicationRecord, Inspection, type Slice } from '#/inspection/records.shared';
import { PreflightProcess as PreflightProcessRecord } from '#/preflight/records.shared';
import { readAggregated } from '#/preflight/preflight';
import { InDesign } from '#/scripting/application';
import { file, pick, picked, properties, read, unavailable } from '#/scripting/properties';
import { collect, reference, referenceUnsafe } from '#/scripting/specifiers';
import { overrides, readDiffering, styleRecord } from '#/styles/based-on';
import { fontRecord } from '#/text/fonts';
import { Story as StoryRecord, Text as TextRecord } from '#/text/records.shared';
import { TextSettings } from '#/text/settings';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readFullName = (document: Document) => Effect.flatMap(Effect.try({ try: () => document.saved, catch: HostError.refused(`saved of ${document.toSpecifier()}`) }), (saved) => (saved ? file(document, 'fullName') : Effect.succeedNone));
const readings = Effect.fn('readings')(function* (found: InDesignDOMObject<unknown>, wanted: Option.Option<readonly string[]>) {
    const { declaration } = yield* InDesign;
    const missing = Option.getOrElse(wanted, Array.empty<string>).filter((name) => !Predicate.hasProperty(found, name));
    yield* Array.isReadonlyArrayEmpty(missing) ? Effect.void : Unmatched.of({ subject: `field of ${found.toSpecifier()}`, query: Option.some(missing.join(', ')), candidates: Record.keys(declaration(found.constructorName).fields) });
    const held = yield* Option.match(wanted, {
        onNone: () => properties(found).pipe(Effect.map(Record.collect((name, value): readonly [string, Result.Result<unknown, HostError>] => [name, Result.succeed(value)]))),
        onSome: (names) =>
            Effect.sync(() =>
                Array.map(names, (name): readonly [string, Result.Result<unknown, HostError>] => {
                    const refused = HostError.refused(`${found.toSpecifier()} ${name}`);
                    return [name, Option.match(unavailable(found, name, false), { onSome: (reason) => Result.fail(refused(reason)), onNone: () => Result.try({ try: (): unknown => Reflect.get(found, name), catch: refused }) })];
                }),
            ),
    });
    return yield* Effect.forEach(held, ([name, value]) =>
        Effect.fromResult(value).pipe(
            Effect.flatMap((each) => (Predicate.isPromise(each) ? Effect.map(file(found, name), Option.getOrNull) : Effect.succeed(each ?? null))),
            Effect.result,
            Effect.map((each) => ({ name, value: each })),
        ),
    );
});
const applicationRecord = Effect.fnUntraced(function* (app: Application) {
    const host = yield* InDesign;
    const opened = yield* Effect.option(InDesign.current);
    const documents = yield* Effect.forEach(app.documents.everyItem().getElements(), (document) => readFullName(document).pipe(Effect.bindTo('fullName'), Effect.map(Struct.assign({ document }))));
    const window = Option.liftThrowable(() => app.activeWindow.toSpecifier())();
    const selected = yield* Effect.try({ try: () => (app.windows.length === 0 ? [] : app.selection), catch: HostError.refused('selection') });
    const selection = yield* Effect.forEach(selected, (item) =>
        Effect.transposeOption(Option.map(Option.liftPredicate(item, host.overridable), overrides)).pipe(
            Effect.flatMap((overridden) =>
                Effect.try({
                    try: () => ({
                        ...referenceUnsafe(item),
                        contents: Predicate.hasProperty(item, 'contents') ? Option.some<unknown>(item.contents) : Option.none(),
                        parentStory: Option.map(Option.liftPredicate(item, host.storied), Struct.get('parentStory')),
                        overrides: overridden,
                    }),
                    catch: HostError.refused('selection'),
                }),
            ),
        ),
    );
    const panels = Array.getSomes(Array.makeBy(app.panels.length, (index) => Option.map(Option.filter(Option.fromUndefinedOr(app.panels.item(index)), Struct.get('visible')), Struct.get('name'))));
    return yield* pick(ApplicationRecord, app, () => ({
        toolBoxTools: { ...picked(ApplicationRecord.fields.toolBoxTools, app.toolBoxTools), tools: Array.map(host.members(host.UITools), (tool) => tool.toString()) },
        panels,
        documents: Array.map(documents, ({ document, fullName }) => ({ ...picked(ApplicationRecord.fields.documents.value, document, ['fullName']), fullName })),
        current: Option.map(opened, (document) => ({ document: document.toSpecifier(), window, selection, overset: overset(document), undo: { mode: app.activeScriptUndoMode, name: document.undoName, history: document.undoHistory } })),
    }));
});
const documentRecord = Effect.fnUntraced(function* (document: Document) {
    const [fullName, settings] = yield* Effect.all([readFullName(document), TextSettings.read(document.textDefaults)]);
    return yield* pick(DocumentRecord, document, () => ({
        fullName,
        overset: overset(document),
        links: Record.map(Array.groupBy(document.links.everyItem().status, globalThis.String), Array.length),
        textDefaults: { ...picked(DocumentRecord.fields.textDefaults, document.textDefaults, ['settings']), settings },
    }));
});
const spreadRecord = Effect.fnUntraced(function* (spread: Spread | MasterSpread) {
    const pages = yield* Effect.forEach(spread.pages.everyItem().getElements(), (page) => extent(page).pipe(Effect.bindTo('extent'), Effect.map(Struct.assign({ page }))));
    return yield* pick(Inspection.View, spread, () => ({ pages: Array.map(pages, ({ page, extent: bounds }) => ({ ...picked(SpreadRecord.fields.pages.value, page, ['extent']), extent: bounds })) }));
});
const textRecord = (slice: Slice) =>
    Effect.fnUntraced(function* (source: Text | TextFrame | TextPath) {
        const host = yield* InDesign;
        const text = host.frame(source) ? source.texts.item(0) : source;
        const [overridden, settings] = yield* Effect.all([overrides(text), TextSettings.read(text)]);
        const ranges = slice.of(text.textStyleRanges.everyItem().getElements());
        const run = TextRecord.fields.runs.value;
        const runs = yield* Effect.forEach(
            ranges,
            Effect.fnUntraced(function* (range: TextStyleRange) {
                const refused = HostError.refused(range.toSpecifier());
                const [held, base] = yield* Effect.all([properties(range), Effect.try({ try: () => ({ ...range.appliedParagraphStyle.properties, ...Record.filter(range.appliedCharacterStyle.properties, (value) => !(value === null || value === '' || host.nothing(value))) }), catch: refused })]);
                const [own, styled] = yield* Effect.all([readDiffering(range, held, base, { ...run.fields, ...TextRecord.fields }), TextSettings.read(range)]);
                return yield* Effect.try({ try: () => ({ ...picked(run, range, ['designAxes', 'settings', 'differing']), designAxes: Result.try(() => range.designAxes), settings: styled, differing: own }), catch: refused });
            }),
        );
        return yield* pick(TextRecord, text, () => ({ overrides: overridden, runs, settings }));
    });
const recordOf = (host: InDesign['Service'], found: unknown, slice: Slice) =>
    Match.value(found).pipe(
        Match.when(host.application, applicationRecord),
        Match.when(host.document, documentRecord),
        Match.when(host.page, (page) => Effect.flatMap(extent(page), (bounds) => pick(PageRecord, page, Function.constant({ extent: bounds })))),
        Match.whenOr(host.spread, host.masterSpread, spreadRecord),
        Match.when(host.style, styleRecord),
        Match.when(host.story, (story) => pick(StoryRecord, story, () => ({ overset: oversetCharacters(story), styles: Array.dedupe(Array.map(story.paragraphs.everyItem().appliedParagraphStyle, ({ name }) => name)) }))),
        Match.whenOr(host.text, host.frame, textRecord(slice)),
        Match.when(host.font, fontRecord),
        Match.when(host.preflightProcess, (process) => pick(PreflightProcessRecord, process, () => ({ aggregatedResults: readAggregated(process) }))),
        Match.when(
            (value: unknown): value is InDesignDOMObject<unknown> => host.domObject(value) && Object.hasOwn(Inspection.View.cases, value.constructorName),
            (object) => pick(Inspection.View, object),
        ),
        Match.option,
        Effect.transposeOption,
    );
const inspectObject = Effect.fn('inspectObject')(function* (found: InDesignDOMObject<unknown>, fields: Option.Option<readonly string[]>, slice: Slice) {
    const host = yield* InDesign;
    const shown = yield* recordOf(host, found, slice);
    const entries = yield* readings(
        found,
        Option.orElse(fields, () => Option.as(shown, Record.keys(Record.filter(host.declaration(found.constructorName).fields, ({ collection }, name) => Option.isSome(collection) && Predicate.hasProperty(found, name))))),
    );
    const [collections, scalars] = Array.partition(
        entries,
        Match.type<(typeof entries)[number]>().pipe(
            Match.when({ value: { _tag: 'Success', success: host.collection } }, ({ name, value }) => ({ name, ...collect(value.success) })),
            Match.result,
        ),
    );
    return Inspection.Object.make({ ...(yield* reference(found)), view: shown, fields: yield* read(Inspection.Readings, found.toSpecifier(), () => scalars), collections });
});
const readItems = (items: readonly InDesignDOMObject<unknown>[], fields: Option.Option<readonly string[]>) => Effect.forEach(items, (item) => Effect.zipWith(reference(item), readings(item, Option.orElseSome(fields, Array.empty)).pipe(Effect.bindTo('fields')), Struct.assign));

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspectObject, readItems };
