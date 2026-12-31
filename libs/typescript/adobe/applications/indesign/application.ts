import { ObjectModelError } from '@rasm/object-model/errors';
import { ObjectModel } from '@rasm/object-model/model';
import { preserveProperties } from '@rasm/object-model/preserve-properties';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { lookup } from '@rasm/search/lookup';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPlugin } from '@rasm/uxp/plugin';
import indesign from 'adobe:indesign';
import type { File } from 'adobe:uxp';
import { Array, ByteSize, Cause, Context, Effect, Equal, Fiber, FileSystem, flow, Match, MutableHashSet, Option, Predicate, PubSub, Record, Result, Schedule, Schema, Scope, Stream, Struct } from 'effect';
import { Url } from 'effect/http';
import { objectModel } from '#/dist/object-model';
import { UndoStep } from '#/undo-step';

// --- [VALUES] --------------------------------------------------------------------------

const BUNDLE = /(?<=\.app)(?:\/.*)?$|(?<=[^\/])$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Enumerations = { readonly [K in keyof typeof indesign as (typeof indesign)[K] extends typeof indesign.Enumeration ? K : never]: Extract<(typeof indesign)[K][keyof (typeof indesign)[K]], indesign.Enumerator> };
type ListenerKey = { readonly specifier: string; readonly type: keyof indesign.InDesignEventMap };

class InDesign extends Context.Service<InDesign>()('@rasm/indesign/application/InDesign', {
    make: Effect.gen(function* () {
        const [hub, model] = yield* Effect.all([PubSub.unbounded<readonly [ListenerKey, indesign.Event]>(), Effect.cached(Effect.suspend(() => Effect.orDie(decodeModel(objectModel))))]);
        const inherit: <T extends object>(prototype: T) => T = Object.create;
        const listening = MutableHashSet.empty<ListenerKey>();
        const listen = Effect.fnUntraced(function* (target: indesign.EventTargetDOMObject<unknown>, types: readonly ListenerKey['type'][]) {
            const { id } = yield* UxpPlugin;
            const subscription = yield* PubSub.subscribe(hub);
            const specifier = target.toSpecifier();
            const wanted = new Set(types);
            yield* Effect.forEach(
                wanted,
                (type) => {
                    const key = { specifier, type };
                    const name = `${id}:${type}`;
                    const notify = (event: indesign.Event) => {
                        PubSub.publishUnsafe(hub, [key, event]);
                    };
                    return MutableHashSet.has(listening, key)
                        ? Effect.void
                        : Effect.try({
                              try: () => {
                                  const { eventListeners } = target;
                                  [eventListeners.itemByName(name)].filter(Struct.get('isValid')).forEach((stale) => {
                                      stale.remove();
                                  });
                                  eventListeners.add(type, notify, false, { name });
                                  MutableHashSet.add(listening, key);
                              },
                              catch: ObjectModelError.refused(`listener ${name}`),
                          });
                },
                { discard: true },
            );
            return Stream.fromSubscription(subscription).pipe(Stream.filterMap(([key, event]) => (key.specifier === specifier && wanted.has(key.type) ? Result.succeed(event) : Result.failVoid)));
        });
        return Object.assign(inherit(indesign), { model, listen });
    }),
}) {
    // --- [KINDS]

    static readonly #hasMember =
        <T extends indesign.InDesignDOMObject<unknown>>(member: keyof T & string) =>
        (value: unknown): value is T =>
            InDesign.is.Object(value) && Predicate.hasProperty(value, member);

    static readonly is = {
        Object: (value: unknown): value is indesign.InDesignDOMObject<unknown> => Predicate.hasProperty(value, 'toSpecifier'),
        Named: InDesign.#hasMember<indesign.ReadonlyNamedDOMObject<unknown>>('name'),
        Collection: (value: unknown): value is indesign.BaseCollection<unknown, unknown, indesign.InDesignDOMObject<unknown, 'plural'> & { readonly getElements: () => indesign.InDesignDOMObject<unknown>[] }> & Pick<indesign.InDesignDOMObject<unknown>, 'constructorName'> => Predicate.hasProperty(value, 'everyItem'),
        Enumerator: (value: unknown): value is indesign.Enumerator => value instanceof indesign.Enumerator,
        Application: InDesign.#hasMember<indesign.Application>('menuActions'),
        Document: InDesign.#hasMember<indesign.Document>('createTOC'),
        Page: InDesign.#hasMember<indesign.Page>('documentOffset'),
        Spread: InDesign.#hasMember<indesign.Spread>('spreadHidden'),
        MasterSpread: InDesign.#hasMember<indesign.MasterSpread>('namePrefix'),
        Layer: InDesign.#hasMember<indesign.Layer>('layerColor'),
        Link: InDesign.#hasMember<indesign.Link>('linkResourceURI'),
        Swatch: InDesign.#hasMember<indesign.AnySwatch>('parentColorGroup'),
        PageItem: InDesign.#hasMember<indesign.PageItem>('itemLayer'),
        Story: InDesign.#hasMember<indesign.Story | indesign.XmlStory>('textContainers'),
        Text: InDesign.#hasMember<indesign.Text>('parentTextFrames'),
        TextDefault: (value: unknown): value is indesign.TextDefault => InDesign.is.Object(value) && value.constructorName === ('TextDefault' satisfies indesign.TextDefault['constructorName']),
        TextFrame: InDesign.#hasMember<indesign.TextFrame | indesign.TextPath>('textFrameIndex'),
        Style: InDesign.#hasMember<indesign.ParagraphStyle | indesign.CharacterStyle | indesign.ObjectStyle | indesign.TableStyle | indesign.CellStyle>('basedOn'),
        ParagraphStyle: InDesign.#hasMember<indesign.ParagraphStyle>('nestedGrepStyles'),
        Font: InDesign.#hasMember<indesign.Font>('postscriptName'),
        MenuAction: InDesign.#hasMember<indesign.MenuAction>('invoke'),
        EventListener: InDesign.#hasMember<indesign.EventListener>('handler'),
        PreflightProcess: InDesign.#hasMember<indesign.PreflightProcess>('aggregatedResults'),
    };

    static readonly hasMember =
        <const K extends Extract<keyof indesign.Document | keyof indesign.Text, string>>(member: K) =>
        (value: unknown): value is indesign.InDesignDOMObject<unknown> & (K extends keyof indesign.Text ? Pick<indesign.Text, K> : Pick<indesign.Document, K & keyof indesign.Document>) =>
            InDesign.is.Object(value) && Predicate.hasProperty(value, member);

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
        return yield* lookup<indesign.Enumerator>(yield* InDesign.enumerators(enumerationName), { subject: `${enumeration} member`, name: member, names: (each) => [each.toString()] });
    });

    // --- [EVENTS]

    static readonly listen = (...args: Parameters<InDesign['Service']['listen']>) => Stream.unwrap(InDesign.use(({ listen }) => listen(...args)));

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

    static readonly selection = InDesign.use(({ app }) => Effect.try({ try: (): readonly indesign.InDesignDOMObject<unknown>[] => (app.windows.length === 0 ? [] : app.selection), catch: ObjectModelError.refused('selection') }));

    static readonly resolveAll = Effect.fn('InDesign.resolveAll')(function* (specifier: Specifier) {
        const { app, ScriptLanguage } = yield* InDesign;
        const query = specifier.path;
        const resolvePath = (address: Specifier) => {
            const requested = kindOf(address);
            return Option.liftThrowable((): unknown => app.doScript('resolve(arguments[0])', ScriptLanguage.JAVASCRIPT, [address.path]))().pipe(
                Option.map(Array.ensure<unknown>),
                Option.filter((objects): objects is indesign.InDesignDOMObject<unknown>[] => objects.every((each) => InDesign.is.Object(each) && each.isValid && (Option.isNone(requested) || Equal.equals(readKind(each.toSpecifier()), requested)))),
            );
        };
        const listResolved = flow(resolvePath, Option.getOrElse(Array.empty));
        const parentFieldValues = (matches: Predicate.Predicate<(typeof ObjectModel.Type)['fields'][string][string]>) => {
            const [parent] = listResolved(specifier.parent());
            return parent === undefined ? Effect.succeed([]) : Effect.map(InDesign.declaration(parent.constructorName), ({ fields }) => Record.keys(Record.filter(fields, matches)).flatMap((name) => Array.ensure<unknown>(Reflect.get(parent, name))));
        };
        const refuseSelected = (selector: typeof Specifier.Selector.Type) => {
            const siblings = listResolved(specifier.collection());
            return Specifier.Selector.match(selector, {
                Index: () => SearchError.from({ _tag: 'Missing' }, Array.match(siblings, { onEmpty: () => 'object', onNonEmpty: (all) => `object among indexes 0 to ${all.length - 1}` }), { query })(),
                Key: ({ key, value }) => {
                    const [first] = siblings;
                    return parentFieldValues(({ array }) => first !== undefined && key === 'name' && Option.exists(array, (classes) => classes.includes(first.constructorName))).pipe(
                        Effect.map((objects) => objects.filter(InDesign.is.Named).filter(({ name }) => name === `${value}`)),
                        Effect.flatMap((sameNamed) => SearchError.from({ _tag: 'Missing' }, 'object', { query, candidates: Array.dedupe(Array.map([...siblings, ...sameNamed], (each) => each.toSpecifier())) })()),
                    );
                },
            });
        };
        const listCollection = Effect.gen(function* () {
            const collections = Array.flatMapNullishOr((yield* parentFieldValues(({ collection }) => Option.isSome(collection))).filter(InDesign.is.Collection), (items) => items.everyItem());
            const collection = Array.findFirst(collections, (every) => every.toSpecifier() === query);
            return yield* Effect.fromOption(
                Option.map(collection, (every) => every.getElements()),
                () => SearchError.from({ _tag: 'Missing' }, 'object', { query, candidates: Array.map(collections, (every) => every.toSpecifier()) })(),
            );
        });
        return yield* Option.match(resolvePath(specifier), {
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
            Effect.filterOrFail(Predicate.isTupleOf(1), (objects) => SearchError.from({ _tag: objects.length === 0 ? 'Missing' : 'Ambiguous' }, 'object', { query: specifier.path, candidates: Array.map(objects, (each) => each.toSpecifier()) })()),
            Effect.map(([only]) => only),
        );

    static readonly document = (specifier: Specifier) =>
        InDesign.use(({ app }) => Effect.filterOrFail(InDesign.resolve(specifier), InDesign.is.Document, () => SearchError.from({ _tag: 'Missing' }, 'open document', { query: specifier.path, candidates: Array.map(app.documents.everyItem().getElements(), (open) => open.toSpecifier()) })()));

    // --- [EXECUTION]

    static readonly bundle = InDesign.use(({ app }) => Effect.tryPromise({ try: () => app.fullName, catch: ObjectModelError.refused('application fullName') })).pipe(
        Effect.flatMap((entry) => decodeEntry(entry)),
        Effect.map(({ url }) => Url.setPathname(url, url.pathname.replace(BUNDLE, '/'))),
    );

    static readonly suppressDialogs = InDesign.use((host) => preserveProperties(host.app.scriptPreferences, UndoStep.preferences(host)));

    static readonly commit = <A, E, R>(label: string, body: Effect.Effect<A, E, R>): Effect.Effect<A, E | ObjectModelError, R | InDesign> =>
        InDesign.use((host) => {
            const { app, SaveOptions } = host;
            const openIds = app.documents.everyItem().id;
            const step = UxpApplication.commit(label, (run) => UndoStep.run(host, run, label), body).pipe(Effect.onError(() => Effect.forEach(Array.difference(app.documents.everyItem().id, openIds), (id) => Effect.sync(() => app.documents.itemByID(id).close(SaveOptions.NO)), { discard: true })));
            return Effect.scopedWith((quiet) => Effect.andThen(Scope.provide(InDesign.suppressDialogs, quiet), step));
        });

    static readonly render = Effect.fn('InDesign.render')(function* (target: Specifier, { nativePath }: Pick<File, 'nativePath'>, options: Partial<indesign.PNGExportPreference> = {}) {
        const [{ app, ExportFormat, PNGExportRangeEnum, PNGColorSpaceEnum, PNGQualityEnum }, files] = yield* Effect.all([InDesign, FileSystem.FileSystem]);
        const object = yield* Effect.filterOrFail(
            InDesign.resolve(target),
            (value): value is indesign.Document | indesign.Page | indesign.Spread | indesign.PageItem => InDesign.is.Document(value) || (InDesign.is.Page(value) && InDesign.is.Spread(value.parent)) || InDesign.is.Spread(value) || InDesign.is.PageItem(value),
            () => SearchError.from({ _tag: 'Missing' }, 'document, document page, spread, or page item', { query: target.path })(),
        );
        const { source, range } = Match.value(object).pipe(
            Match.when(InDesign.is.Document, (each) => ({ source: each, range: { pageString: '+1', exportingSpread: true } })),
            Match.when(InDesign.is.Page, (each) => ({ source: each.parent.parent, range: { pageString: `+${each.documentOffset + 1}`, exportingSpread: false } })),
            Match.when(InDesign.is.Spread, (each) => ({ source: each.parent, range: { pageString: `+${each.pages.firstItem().documentOffset + 1}`, exportingSpread: true } })),
            Match.orElse((each) => ({ source: each, range: {} })),
        );
        const refusal = ObjectModelError.refused(`PNG export of ${object.toSpecifier()}`);
        yield* preserveProperties(app.pngExportPreferences, {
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
        yield* Effect.try({ try: () => source.exportFile(ExportFormat.PNG_FORMAT, nativePath), catch: refusal }).pipe(
            Effect.andThen(Effect.mapError(files.stat(nativePath), refusal)),
            Effect.filterOrFail(
                ({ size }) => ByteSize.toBigInt(size) > 0n,
                () => refusal(),
            ),
        );
    }, Effect.scoped);

    static readonly export = (target: Specifier, { nativePath }: Pick<File, 'nativePath'>, format: indesign.ExportFormat, { preset, versionComments }: { readonly preset?: indesign.PDFExportPreset | undefined; readonly versionComments?: string | undefined } = {}) =>
        Stream.unwrap(
            Effect.gen(function* () {
                const [
                    {
                        TaskState,
                        Document: { AFTER_EXPORT, FAILED_EXPORT },
                    },
                    document,
                ] = yield* Effect.all([InDesign, InDesign.document(target)]);
                const refusal = ObjectModelError.refused(`export of ${target.path} to ${nativePath}`);
                const ended = yield* InDesign.listen(document, [AFTER_EXPORT, FAILED_EXPORT]).pipe(Stream.runHead, Effect.forkScoped({ startImmediately: true }));
                const task = yield* Effect.acquireRelease(Effect.try({ try: () => document.asynchronousExportFile(format, nativePath, false, preset, versionComments), catch: refusal }), (running) =>
                    Effect.sync(() => running.cancelTask()).pipe(Effect.when(Effect.sync(() => !TaskState.COMPLETED.equals(running.status)))),
                );
                const exported = Fiber.join(ended).pipe(
                    Effect.filterOrFail(
                        Option.exists(({ eventType }) => eventType === AFTER_EXPORT),
                        () => refusal(new Cause.UnknownError(task.alerts, task.alerts.map(([, message]) => String(message)).join('\n'))),
                    ),
                );
                return Stream.fromEffectSchedule(Effect.try({ try: () => task.percentDone, catch: refusal }), Schedule.spaced('250 millis')).pipe(Stream.changes, Stream.interruptWhen(exported));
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

    static readonly layer = UxpApplication.host(this);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEntry = Schema.decodeUnknownEffect(UxpHost.Entry.mapFields(Struct.assign({ url: Schema.Union([Schema.URLFromString, Schema.URL]) })));
const decodeModel = Schema.decodeEffect(Schema.fromJsonString(ObjectModel));

const kindOf = (specifier: Specifier) => Option.flatMap(specifier.key('id'), () => Option.map(specifier.last, Struct.get('kind')));
const readKind = flow(Schema.decodeOption(Specifier.FromString), Option.flatMap(kindOf));

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesign };
