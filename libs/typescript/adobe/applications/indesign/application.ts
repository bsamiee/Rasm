import { ObjectModelError } from '@rasm/object-model/errors';
import { ObjectModel } from '@rasm/object-model/model';
import { preserve } from '@rasm/object-model/preserve';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { lookup } from '@rasm/search/lookup';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPlugin } from '@rasm/uxp/plugin';
import indesign, {
    type AnySwatch,
    type Application,
    type BaseCollection,
    type CellStyle,
    type CharacterStyle,
    type Document,
    type Enumerator,
    type Event,
    type EventListener,
    type EventTargetDOMObject,
    type ExportFormat,
    type Font,
    type InDesignDOMObject,
    type InDesignEventMap,
    type Link,
    type MasterSpread,
    type MenuAction,
    type ObjectStyle,
    type Page,
    type PageItem,
    type PDFExportPreset,
    type ParagraphStyle,
    type PNGExportPreference,
    type PreflightProcess,
    type ReadonlyNamedDOMObject,
    type Spread,
    type Story,
    type TableStyle,
    type Text,
    type TextDefault,
    type TextFrame,
    type TextPath,
    type XmlStory,
} from 'adobe:indesign';
import type { File } from 'adobe:uxp';
import { Array, ByteSize, Cause, Context, Effect, Equal, Fiber, FileSystem, flow, Layer, Match, MutableHashSet, Option, Predicate, PubSub, Record, Result, Schedule, Schema, Scope, Stream, Struct } from 'effect';
import { Url } from 'effect/http';
import { objectModel } from '#/dist/object-model';
import { scriptPreferences } from '#/script-preferences';
import { runInUndoStep } from '#/undo-step';

// --- [VALUES] --------------------------------------------------------------------------

const BUNDLE = /(?<=\.app)(?:\/.*)?$|(?<=[^\/])$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Enumerations = { readonly [K in keyof typeof indesign as (typeof indesign)[K] extends typeof indesign.Enumeration ? K : never]: Extract<(typeof indesign)[K][keyof (typeof indesign)[K]], Enumerator> };

type ListenerKey = { readonly specifier: string; readonly type: keyof InDesignEventMap };

class InDesign extends Context.Service<InDesign>()('@rasm/indesign/application/InDesign', {
    make: Effect.gen(function* () {
        const [hub, model] = yield* Effect.all([PubSub.unbounded<readonly [ListenerKey, Event]>(), Effect.cached(Effect.suspend(() => Effect.orDie(decodeModel(objectModel))))]);
        const inherit: <T extends object>(prototype: T) => T = Object.create;
        const listening = MutableHashSet.empty<ListenerKey>();
        const addListener = (id: string, target: EventTargetDOMObject<unknown>, type: keyof InDesignEventMap) => {
            const key = { specifier: target.toSpecifier(), type };
            const name = `${id}:${type}`;
            return Effect.try({
                try: () => {
                    const { eventListeners } = target;
                    [eventListeners.itemByName(name)].filter(Struct.get('isValid')).forEach((stale) => {
                        stale.remove();
                    });
                    eventListeners.add(
                        type,
                        (event: Event) => {
                            PubSub.publishUnsafe(hub, [key, event]);
                        },
                        false,
                        { name },
                    );
                    MutableHashSet.add(listening, key);
                },
                catch: ObjectModelError.refused(`listener ${name}`),
            }).pipe(Effect.when(Effect.sync(() => !MutableHashSet.has(listening, key))), Effect.as(key));
        };
        return Object.assign(inherit(indesign), {
            model,
            listen: Effect.fnUntraced(function* (target: EventTargetDOMObject<unknown>, types: readonly (keyof InDesignEventMap)[]) {
                const { id } = yield* UxpPlugin;
                const subscription = yield* PubSub.subscribe(hub);
                const keys = yield* Effect.forEach(types, (type) => addListener(id, target, type));
                return Stream.fromSubscription(subscription).pipe(Stream.filterMap(([key, event]) => (Array.contains(keys, key) ? Result.succeed(event) : Result.failVoid)));
            }),
        });
    }),
}) {
    // --- [KINDS]

    static readonly #hasMember =
        <T extends InDesignDOMObject<unknown>>(member: keyof T & string) =>
        (value: unknown): value is T =>
            Predicate.hasProperty(value, 'toSpecifier') && Predicate.hasProperty(value, member);
    static readonly is = {
        Object: InDesign.#hasMember<InDesignDOMObject<unknown>>('toSpecifier'),
        Named: InDesign.#hasMember<ReadonlyNamedDOMObject<unknown>>('name'),
        Collection: (value: unknown): value is BaseCollection<unknown, unknown, InDesignDOMObject<unknown, 'plural'> & { readonly getElements: () => InDesignDOMObject<unknown>[] }> & Pick<InDesignDOMObject<unknown>, 'constructorName'> => Predicate.hasProperty(value, 'everyItem'),
        Enumerator: (value: unknown): value is Enumerator => value instanceof indesign.Enumerator,
        Application: InDesign.#hasMember<Application>('menuActions'),
        Document: InDesign.#hasMember<Document>('createTOC'),
        Page: InDesign.#hasMember<Page>('documentOffset'),
        Spread: InDesign.#hasMember<Spread>('spreadHidden'),
        MasterSpread: InDesign.#hasMember<MasterSpread>('namePrefix'),
        Layer: InDesign.#hasMember<indesign.Layer>('layerColor'),
        Link: InDesign.#hasMember<Link>('linkResourceURI'),
        Swatch: InDesign.#hasMember<AnySwatch>('parentColorGroup'),
        PageItem: InDesign.#hasMember<PageItem>('itemLayer'),
        Story: InDesign.#hasMember<Story | XmlStory>('textContainers'),
        Text: InDesign.#hasMember<Text>('parentTextFrames'),
        TextDefault: (value: unknown): value is TextDefault => InDesign.is.Object(value) && value.constructorName === ('TextDefault' satisfies TextDefault['constructorName']),
        TextFrame: InDesign.#hasMember<TextFrame | TextPath>('textFrameIndex'),
        Style: InDesign.#hasMember<ParagraphStyle | CharacterStyle | ObjectStyle | TableStyle | CellStyle>('basedOn'),
        ParagraphStyle: InDesign.#hasMember<ParagraphStyle>('nestedGrepStyles'),
        Font: InDesign.#hasMember<Font>('postscriptName'),
        MenuAction: InDesign.#hasMember<MenuAction>('invoke'),
        EventListener: InDesign.#hasMember<EventListener>('handler'),
        PreflightProcess: InDesign.#hasMember<PreflightProcess>('aggregatedResults'),
    };
    static readonly has = {
        parentStory: InDesign.#hasMember<InDesignDOMObject<unknown> & Pick<Text, 'parentStory'>>('parentStory'),
        textHasOverrides: InDesign.#hasMember<InDesignDOMObject<unknown> & Pick<Text, 'textHasOverrides'>>('textHasOverrides'),
        texts: InDesign.#hasMember<InDesignDOMObject<unknown> & Pick<Text, 'texts'>>('texts'),
        textStyleRanges: InDesign.#hasMember<InDesignDOMObject<unknown> & Pick<Text, 'textStyleRanges'>>('textStyleRanges'),
    };
    static readonly hasMember =
        <const K extends Extract<keyof Document | keyof Text, string>>(member: K) =>
        (value: unknown): value is InDesignDOMObject<unknown> & (K extends keyof Text ? Pick<Text, K> : Pick<Document, K & keyof Document>) =>
            Predicate.hasProperty(value, 'toSpecifier') && Predicate.hasProperty(value, member);
    static readonly isNothing = (value: unknown): boolean => InDesign.is.Enumerator(value) && indesign.NothingEnum.NOTHING.equals(value);
    static readonly declaration = (kind: string) => InDesign.use(({ model }) => Effect.map(model, ({ fields, methods }) => ({ fields: fields[kind] ?? {}, methods: methods[kind] ?? {} })));
    static readonly enumerators = <K extends keyof Enumerations>(enumeration: K) =>
        InDesign.use((host) =>
            Effect.map(host.model, ({ enumerations }) =>
                Record.get(enumerations, enumeration).pipe(
                    Option.getOrElse(Array.empty<string>),
                    Array.map((name): unknown => Reflect.get(host[enumeration], name)),
                    Array.filter((member): member is Enumerations[K] => InDesign.is.Enumerator(member)),
                ),
            ),
        );
    static readonly enumerator = Effect.fnUntraced(function* (enumeration: string, member: string) {
        const { enumerations } = yield* InDesign.use(Struct.get('model'));
        const enumerationName = yield* Effect.fromOption(
            Option.liftPredicate(enumeration, (name): name is keyof Enumerations => Record.has(enumerations, name)),
            () => SearchError.from({ _tag: 'Missing' }, 'enumeration', { query: enumeration, candidates: Record.keys(enumerations) })(),
        );
        return yield* lookup<Enumerator>(yield* InDesign.enumerators(enumerationName), { subject: `${enumeration} member`, name: member, names: (each) => [each.toString()] });
    });

    // --- [EVENTS]

    static readonly listen = (target: EventTargetDOMObject<unknown>, types: readonly (keyof InDesignEventMap)[]) => Stream.unwrap(InDesign.use(({ listen }) => listen(target, types)));
    static readonly events = InDesign.useSync(({ app, Document: { AFTER_OPEN, AFTER_SAVE, BEFORE_CLOSE } }) => InDesign.listen(app, [AFTER_OPEN, AFTER_SAVE, BEFORE_CLOSE])).pipe(
        Stream.unwrap,
        Stream.filterMap(({ eventType, target }) => (InDesign.is.Document(target) ? Result.succeed({ name: eventType, target: Option.some(target.toSpecifier()), detail: Option.none() }) : Result.failVoid)),
    );

    // --- [OBJECTS]

    static readonly currentDocument = InDesign.use(({ app }) => {
        const open = app.documents.everyItem().getElements();
        return Option.liftPredicate(open, Predicate.isTupleOf(1)).pipe(
            Option.map(([only]) => only),
            Option.orElse(() => Option.flatMap(Option.liftThrowable((): unknown => app.activeWindow.parent)(), Option.liftPredicate(InDesign.is.Document))),
            Effect.fromOption(() => SearchError.from({ _tag: 'Missing' }, 'document', { candidates: Array.map(open, (each) => each.toSpecifier()) })()),
        );
    });
    static readonly selection = InDesign.use(({ app }) => Effect.try({ try: (): readonly InDesignDOMObject<unknown>[] => (app.windows.length === 0 ? [] : app.selection), catch: ObjectModelError.refused('selection') }));
    static readonly resolveAll = Effect.fn('InDesign.resolveAll')(function* (specifier: Specifier) {
        const { app, ScriptLanguage } = yield* InDesign;
        const query = specifier.path;
        const resolvePath = (path: string, requested = readKind(path)) =>
            Option.liftThrowable((): unknown => app.doScript('resolve(arguments[0])', ScriptLanguage.JAVASCRIPT, [path]))().pipe(
                Option.map(Array.ensure<unknown>),
                Option.filter((found): found is InDesignDOMObject<unknown>[] => found.every((each) => InDesign.is.Object(each) && each.isValid && (Option.isNone(requested) || Equal.equals(readKind(each.toSpecifier()), requested)))),
            );
        const listResolved = flow(resolvePath, Option.getOrElse(Array.empty));
        const held = (holds: Predicate.Predicate<(typeof ObjectModel.Type)['fields'][string][string]>) =>
            Effect.forEach(Array.take(listResolved(specifier.parent().path), 1), (at) => Effect.map(InDesign.declaration(at.constructorName), ({ fields }) => Array.flatMap(Record.keys(Record.filter(fields, holds)), (field) => Array.ensure<unknown>(Reflect.get(at, field))))).pipe(Effect.map(Array.flatten));
        const refuseSelected = Specifier.Selector.match({
            Index: () => {
                const siblings = listResolved(specifier.collection().path);
                return SearchError.from({ _tag: 'Missing' }, Array.match(siblings, { onEmpty: () => 'object', onNonEmpty: (all) => `object among indexes 0 to ${all.length - 1}` }), { query })();
            },
            Key: () => {
                const siblings = listResolved(specifier.collection().path);
                return held(({ array }) => Option.exists(Option.product(Array.head(siblings), array), ([{ constructorName }, classes]) => classes.includes(constructorName))).pipe(
                    Effect.map((related) => related.filter(InDesign.is.Named).filter(({ name }) => Option.contains(specifier.key('name'), name))),
                    Effect.flatMap((related) => SearchError.from({ _tag: 'Missing' }, 'object', { query, candidates: Array.dedupe(Array.map([...siblings, ...related], (each) => each.toSpecifier())) })()),
                );
            },
        });
        const listCollection = Effect.gen(function* () {
            const collections = Array.flatMapNullishOr((yield* held(({ collection }) => Option.isSome(collection))).filter(InDesign.is.Collection), (items) => items.everyItem());
            const found = Array.findFirst(collections, (every) => every.toSpecifier() === specifier.path);
            return yield* Effect.fromOption(
                Option.map(found, (every) => every.getElements()),
                () => SearchError.from({ _tag: 'Missing' }, 'object', { query, candidates: Array.map(collections, (every) => every.toSpecifier()) })(),
            );
        });
        return yield* Option.match(resolvePath(specifier.path, kindOf(specifier)), {
            onSome: Effect.succeed,
            onNone: () =>
                Match.value(specifier).pipe(
                    Match.when({ end: Match.defined }, () => SearchError.from({ _tag: 'Missing' }, 'range', { query })()),
                    Match.when({ isCollection: true }, () => listCollection),
                    Match.orElse(({ last }) => Option.match(Option.flatMapNullishOr(last, Struct.get('selector')), { onNone: () => SearchError.from({ _tag: 'Missing' }, 'object', { query })(), onSome: refuseSelected })),
                ),
        });
    });
    static readonly resolve = (specifier: Specifier) =>
        InDesign.resolveAll(specifier).pipe(
            Effect.filterOrFail(Predicate.isTupleOf(1), (found) => SearchError.from({ _tag: found.length === 0 ? 'Missing' : 'Ambiguous' }, 'object', { query: specifier.path, candidates: Array.map(found, (each) => each.toSpecifier()) })()),
            Effect.map(([only]) => only),
        );
    static readonly document = (specifier: Specifier) =>
        InDesign.use(({ app }) => Effect.filterOrFail(InDesign.resolve(specifier), InDesign.is.Document, () => SearchError.from({ _tag: 'Missing' }, 'open document', { query: specifier.path, candidates: Array.map(app.documents.everyItem().getElements(), (open) => open.toSpecifier()) })()));

    // --- [EXECUTION]

    static readonly bundle = InDesign.use(({ app }) => Effect.tryPromise({ try: () => app.fullName, catch: ObjectModelError.refused('application fullName') })).pipe(
        Effect.flatMap((entry) => decodeEntry(entry)),
        Effect.map(({ url }) => Url.setPathname(url, url.pathname.replace(BUNDLE, '/'))),
    );
    static readonly suppressDialogs = InDesign.use((host) => preserve(host.app.scriptPreferences, scriptPreferences(host)));
    static readonly commit = <A, E, R>(label: string, body: Effect.Effect<A, E, R>): Effect.Effect<A, E | ObjectModelError, R | InDesign> =>
        InDesign.use((host) => {
            const { app, SaveOptions } = host;
            const openIds = app.documents.everyItem().id;
            const step = UxpApplication.commit(label, (run) => runInUndoStep(host, run, label), body).pipe(Effect.onError(() => Effect.forEach(Array.difference(app.documents.everyItem().id, openIds), (id) => Effect.sync(() => app.documents.itemByID(id).close(SaveOptions.NO)), { discard: true })));
            return Effect.acquireUseRelease(
                Scope.make(),
                (quiet) => Effect.andThen(Scope.provide(InDesign.suppressDialogs, quiet), step),
                (quiet, exit) => Scope.close(quiet, exit),
            );
        });
    static readonly render = Effect.fn('InDesign.render')(function* (target: Specifier, { nativePath }: Pick<File, 'nativePath'>, options: Partial<PNGExportPreference> = {}) {
        const [{ app, ExportFormat, PNGExportRangeEnum, PNGColorSpaceEnum, PNGQualityEnum }, files] = yield* Effect.all([InDesign, FileSystem.FileSystem]);
        const found = yield* Effect.filterOrFail(
            InDesign.resolve(target),
            (value): value is Document | Page | Spread | PageItem => InDesign.is.Document(value) || (InDesign.is.Page(value) && InDesign.is.Spread(value.parent)) || InDesign.is.Spread(value) || InDesign.is.PageItem(value),
            () => SearchError.from({ _tag: 'Missing' }, 'document, document page, spread, or page item', { query: target.path })(),
        );
        const { source, range } = Match.value(found).pipe(
            Match.when(InDesign.is.Document, (each) => ({ source: each, range: { pageString: '+1', exportingSpread: true } })),
            Match.when(InDesign.is.Page, (each) => ({ source: each.parent.parent, range: { pageString: `+${each.documentOffset + 1}`, exportingSpread: false } })),
            Match.when(InDesign.is.Spread, (each) => ({ source: each.parent, range: { pageString: `+${each.pages.firstItem().documentOffset + 1}`, exportingSpread: true } })),
            Match.orElse((each) => ({ source: each, range: {} })),
        );
        const refused = ObjectModelError.refused(`PNG export of ${found.toSpecifier()}`);
        yield* preserve(app.pngExportPreferences, {
            pngColorSpace: PNGColorSpaceEnum.RGB,
            pngQuality: PNGQualityEnum.MAXIMUM,
            transparentBackground: false,
            antiAlias: true,
            useDocumentBleeds: false,
            simulateOverprint: false,
            exportingHiddenSpread: true,
            exportResolution: 72,
            ...options,
            pngExportRange: PNGExportRangeEnum.EXPORT_RANGE,
            pngSuffix: '',
            ...range,
        });
        yield* Effect.try({ try: () => source.exportFile(ExportFormat.PNG_FORMAT, nativePath), catch: refused }).pipe(
            Effect.andThen(Effect.mapError(files.stat(nativePath), refused)),
            Effect.filterOrFail(
                ({ size }) => ByteSize.toBigInt(size) > 0n,
                () => refused(),
            ),
        );
    }, Effect.scoped);
    static readonly export = (target: Specifier, { nativePath }: Pick<File, 'nativePath'>, format: ExportFormat, { preset, versionComments }: { readonly preset?: PDFExportPreset | undefined; readonly versionComments?: string | undefined } = {}) =>
        Stream.unwrap(
            Effect.gen(function* () {
                const [
                    {
                        TaskState,
                        Document: { AFTER_EXPORT, FAILED_EXPORT },
                    },
                    document,
                ] = yield* Effect.all([InDesign, InDesign.document(target)]);
                const refused = ObjectModelError.refused(`export of ${target.path} to ${nativePath}`);
                const ended = yield* InDesign.listen(document, [AFTER_EXPORT, FAILED_EXPORT]).pipe(Stream.runHead, Effect.forkScoped({ startImmediately: true }));
                const task = yield* Effect.acquireRelease(Effect.try({ try: () => document.asynchronousExportFile(format, nativePath, false, preset, versionComments), catch: refused }), (held) => Effect.sync(() => held.cancelTask()).pipe(Effect.when(Effect.sync(() => !TaskState.COMPLETED.equals(held.status)))));
                const written = Fiber.join(ended).pipe(
                    Effect.filterOrFail(
                        Option.exists(({ eventType }) => eventType === AFTER_EXPORT),
                        () => refused(new Cause.UnknownError(task.alerts, task.alerts.map(([, message]) => String(message)).join('\n'))),
                    ),
                );
                return Stream.fromEffectSchedule(Effect.try({ try: () => task.percentDone, catch: refused }), Schedule.spaced('250 millis')).pipe(Stream.changes, Stream.interruptWhen(written));
            }),
        );

    // --- [TOOLS]

    static readonly activeTool = InDesign.use(({ app: { toolBoxTools } }) => Effect.try({ try: () => ({ id: toolBoxTools.currentTool.toString(), label: toolBoxTools.currentToolName, hint: toolBoxTools.currentToolHint }), catch: ObjectModelError.refused('current tool') }));
    static readonly tools = InDesign.use(({ UITools }) =>
        Effect.map(
            InDesign.enumerators('UITools'),
            Array.filterMap((tool) => (UITools.NONE.equals(tool) ? Result.failVoid : Result.succeed({ id: tool.toString(), label: tool.toString() }))),
        ),
    );
    static readonly selectTool = (id: string) => InDesign.use(({ app }) => Effect.flatMap(InDesign.enumerator('UITools', id), (currentTool) => Effect.try({ try: () => Object.assign(app.toolBoxTools, { currentTool }), catch: ObjectModelError.refused(`tool ${id}`) }))).pipe(Effect.asVoid);

    // --- [LAYER]

    static readonly layer = UxpApplication.layer({ bundle: InDesign.bundle, render: InDesign.render, events: InDesign.events, suppressDialogs: InDesign.suppressDialogs }).pipe(Layer.provideMerge(Layer.effect(InDesign, InDesign.make)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEntry = Schema.decodeUnknownEffect(UxpHost.Entry.mapFields(Struct.assign({ url: Schema.Union([Schema.URLFromString, Schema.URL]) })));
const decodeModel = Schema.decodeEffect(Schema.fromJsonString(ObjectModel));
const kindOf = (specifier: Specifier) => Option.flatMap(specifier.key('id'), () => Option.map(specifier.last, Struct.get('kind')));
const readKind = flow(Schema.decodeOption(Specifier.FromString), Option.flatMap(kindOf));

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesign };
