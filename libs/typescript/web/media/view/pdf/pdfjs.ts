import { Digits } from '@rasm/intl/digits';
import { Array, type Cause, Deferred, Duration, Effect, Exit, FiberSet, Function, Match, Number, Option, Predicate, Queue, Record, Result, Schema, Scope, Stream, String, Struct, SubscriptionRef, type Types, UndefinedOr } from 'effect';
import { Atom } from 'effect/reactivity';
import { HtmlMount } from 'effect/ui/html';
import { AnnotationEditorType, getDocument, InvalidPDFException, PasswordException, PasswordResponses, PDFDataRangeTransport, PDFWorker, ResponseException } from 'pdfjs-dist/legacy/build/pdf.mjs';
import type { PDFViewer } from 'pdfjs-dist/legacy/web/pdf_viewer.mjs';
import type { DocumentInitParameters } from 'pdfjs-dist/types/src/display/api.js';
import type { FindState } from 'pdfjs-dist/types/web/pdf_find_controller.js';
import type { PDFViewerOptions } from 'pdfjs-dist/types/web/pdf_viewer.js';
import type { DEFAULT_SCALE_VALUE, MAX_SCALE, MIN_SCALE, TextLayerMode } from 'pdfjs-dist/types/web/ui_utils.js';
import { WebMediaError } from '#/errors';
import { DecodedImage } from '#/ingest/decoded-image';
import type { Ladder } from '#/ladder';
import { PdfjsAssets } from '#/view/pdf/pdfjs-assets';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULTS = { scale: 'auto', bounds: { minimum: 0.1, maximum: 25 } } as const satisfies { readonly scale: typeof DEFAULT_SCALE_VALUE; readonly bounds: { readonly minimum: typeof MIN_SCALE; readonly maximum: typeof MAX_SCALE } };

const TEXT_LAYER = { Off: 0, Selectable: 1, SelectableByPermission: 2 } as const satisfies Record<string, (typeof TextLayerMode)[keyof typeof TextLayerMode]>;

const FIND_TYPES = { Find: '', Again: 'again', Refine: 'refine', HighlightAll: 'highlightallchange' } as const;

const FIND_STATUSES = { FOUND: 'Found', NOT_FOUND: 'NotFound', WRAPPED: 'Wrapped', PENDING: 'Pending' } as const satisfies Record<keyof typeof FindState, string>;

const KAF_AND_YEH = [
    ['ک', 'ی'],
    ['ك', 'ي'],
] as const;

const arabicDigits = ['arabext', 'arab'].flatMap((system) => Option.toArray(Digits.of(system)));

const EDITORS = { DISABLE: 'Disabled', NONE: 'None', FREETEXT: 'Text', HIGHLIGHT: 'Highlight', STAMP: 'Image', INK: 'Drawing', POPUP: 'Popup', SIGNATURE: 'Signature', COMMENT: 'Comment' } as const satisfies Record<keyof typeof AnnotationEditorType, string>;

const VIEW_CHANGED_EVENTS = ['pagechanging', 'scalechanging', 'annotationeditormodechanged'] as const;

const FIND_EVENTS = ['updatefindmatchescount', 'updatefindcontrolstate'] as const;

const worker = Atom.make(
    Effect.acquireRelease(
        Effect.sync(() => PDFWorker.create({ port: new Worker(new URL('pdfjs-dist/legacy/build/pdf.worker.min.mjs', import.meta.url), { type: 'module' }) })),
        (created) =>
            Effect.sync(() => {
                created.port.terminate();
                created.destroy();
            }),
    ),
).pipe(Atom.keepAlive);

// --- [TYPES] ---------------------------------------------------------------------------

const ScaleValue = Schema.Union([Schema.Literals(['auto', 'page-actual', 'page-fit', 'page-height', 'page-width']), Schema.TemplateLiteral([Schema.Finite])]);
const Editor = Schema.Literals(Struct.keys(EDITORS).map((key) => AnnotationEditorType[key])).transform(Struct.keys(EDITORS).map((key) => EDITORS[key]));
const MatchesCount = Schema.Struct({ current: Schema.Int, total: Schema.Int });
const FindOptions = Schema.Struct({ caseSensitive: Schema.Boolean, entireWord: Schema.Boolean, matchDiacritics: Schema.Boolean });
const FindStatus = Schema.Literals(Record.values(FIND_STATUSES));
const Snapshot = Schema.Struct({ currentPageNumber: Schema.Int, currentScaleValue: ScaleValue, annotationEditorMode: Editor });
const Gestures = Schema.Struct({ wheelSpeed: Schema.optionalKey(Schema.Finite), bounds: Schema.optionalKey(Schema.Struct({ minimum: Schema.Finite, maximum: Schema.Finite })), drawingDelay: Schema.optionalKey(Schema.Duration) });
const Action = Schema.TaggedUnion({
    StepScale: { delta: Schema.Literals([-1, 1]) },
    SetScale: { value: ScaleValue },
    StepPage: { delta: Schema.Literals([-1, 1]) },
    GoToPage: { page: Schema.Int },
    Rotate: {},
    SetPan: { pan: Schema.Boolean },
    SetEditor: { editor: Editor },
    Find: { query: Schema.String, options: Schema.optionalKey(FindOptions), kind: Schema.Literals(Struct.keys(FIND_TYPES)), previous: Schema.optional(Schema.Boolean) },
    CloseFind: {},
});
const Event = Schema.TaggedUnion({
    Ready: { pageLabels: Schema.NonEmptyArray(Schema.String), snapshot: Snapshot },
    ViewChanged: { snapshot: Snapshot },
    FindUpdated: { matchesCount: MatchesCount, progress: Schema.optionalKey(Schema.Struct({ query: Schema.String, status: FindStatus })) },
    PageRendered: { pageNumber: Schema.Int, failed: Schema.Boolean },
    Failed: { reason: WebMediaError.fields.reason, message: Schema.String },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSnapshot = Schema.decodeUnknownOption(Snapshot);
const encodeEditor = Schema.encodeEffect(Editor);

const classifyOpenError = Match.type<unknown>().pipe(
    Match.when(
        (cause: unknown) => cause instanceof PasswordException && cause.code === PasswordResponses.INCORRECT_PASSWORD,
        () => ({ _tag: 'PasswordRejected' }) as const,
    ),
    Match.when(Match.instanceOf(PasswordException), () => ({ _tag: 'PasswordRequired' }) as const),
    Match.when(
        (cause: unknown) => cause instanceof ResponseException && cause.missing === true,
        () => ({ _tag: 'Missing' }) as const,
    ),
    Match.when(Match.instanceOf(InvalidPDFException), () => ({ _tag: 'Unreadable' }) as const),
    Match.orElse(() => ({ _tag: 'Unavailable' }) as const),
);

const spellings = (query: string) =>
    Array.dedupe([
        query,
        ...KAF_AND_YEH.flatMap(([kaf, yeh]) => {
            const respelled = query.replaceAll(/[كک]/gv, kaf).replaceAll(/[ىيی]/gv, yeh);
            return [Digits.fold(respelled), ...arabicDigits.map((digits) => digits.format(respelled))];
        }),
    ]);

const pageLabel = (labels: readonly string[] | null, index: number) => Array.get(labels ?? [], index).pipe(Option.filter(String.isNonEmpty));

const open = Effect.fn('Pdfjs.open')(function* (source: DocumentInitParameters, subject: string) {
    const pool = yield* Atom.getResult(worker);
    const task = yield* Effect.acquireRelease(
        Effect.sync(() => getDocument({ ...Record.map(PdfjsAssets.folders, (folder) => `${import.meta.env.BASE_URL}${PdfjsAssets.base}/${folder}/`), ...source, worker: pool })),
        (loading) => Effect.promise(() => loading.destroy()),
    );
    return yield* Effect.tryPromise({ try: () => task.promise, catch: (cause) => WebMediaError.from(classifyOpenError(cause), subject)(cause) });
});

const Pdfjs = {
    document: Atom.family((source: DocumentInitParameters & { readonly url: string | URL }) => Atom.make(open(source, `${source.url}`))),
    open,
    readPages: Effect.fn('Pdfjs.readPages')(function* (file: File, { concurrency }: { readonly concurrency: Types.Concurrency }) {
        const unreadable = WebMediaError.from({ _tag: 'Unreadable' }, file.name);
        const fetches = yield* FiberSet.make<void, WebMediaError>();
        const fetchRange = yield* FiberSet.runtime(fetches)();
        const range: PDFDataRangeTransport = Object.assign(new PDFDataRangeTransport(file.size, null), {
            requestDataRange: (begin: number, end: number) => fetchRange(Effect.tryPromise({ try: () => file.slice(begin, end).bytes(), catch: WebMediaError.from({ _tag: 'Unavailable' }, file.name) }).pipe(Effect.flatMap((chunk) => Effect.sync(() => range.onDataRange(begin, chunk))))),
        });
        const failed = fetches.pipe(FiberSet.join, Effect.andThen(Effect.interrupt));
        const document = yield* Effect.raceFirst(open({ range, disableAutoFetch: true, disableStream: true }, file.name), failed);
        const [labels, proxies] = yield* Effect.raceFirst(
            Effect.all([Effect.tryPromise({ try: () => document.getPageLabels(), catch: unreadable }), Effect.forEach(Array.range(1, document.numPages), (number) => Effect.tryPromise({ try: () => document.getPage(number), catch: unreadable }), { concurrency })], { concurrency: 'unbounded' }),
            failed,
        );
        return Array.map(proxies, (page, index) => ({
            ...Struct.pick(page.getViewport({ scale: 1 }), ['width', 'height']),
            ...pageLabel(labels, index).pipe(
                Option.map((label) => ({ label })),
                Option.getOrUndefined,
            ),
        }));
    }, Effect.scoped),
    drawPages: (file: File, { size, ladder, concurrency }: { readonly size: number; readonly ladder: Ladder; readonly concurrency?: Types.Concurrency | undefined }) => {
        const unreadable = WebMediaError.from({ _tag: 'Unreadable' }, file.name);
        return Effect.tryPromise({ try: () => file.bytes(), catch: WebMediaError.from({ _tag: 'Unavailable' }, file.name) }).pipe(
            Effect.flatMap((data) => open({ data }, file.name)),
            Effect.map((source) =>
                Stream.range(1, source.numPages).pipe(
                    Stream.mapEffect(
                        Effect.fnUntraced(function* (number: number) {
                            const page = yield* Effect.tryPromise({ try: () => source.getPage(number), catch: unreadable });
                            const { width, height } = page.getViewport({ scale: 1 });
                            const viewport = page.getViewport({ scale: size / Number.max(width, height) });
                            const canvas = yield* Effect.acquireRelease(
                                Effect.sync(() => Object.assign(document.createElement('canvas'), { width: Number.max(1, Math.round(viewport.width)), height: Number.max(1, Math.round(viewport.height)) })),
                                (surface) => Effect.sync(() => Object.assign(surface, { width: 0, height: 0 })),
                            );
                            const schedule = yield* FiberSet.makeRuntime();
                            const task = page.render({ canvas, viewport, intent: 'print' });
                            Object.assign(task, { onContinue: (proceed: () => void) => schedule(Effect.andThen(Effect.yieldNow, Effect.sync(proceed))) });
                            yield* Effect.onInterrupt(Effect.tryPromise({ try: () => task.promise, catch: unreadable }), () => Effect.sync(() => task.cancel()));
                            const image = yield* DecodedImage.decode(canvas, file.name);
                            return yield* image.renditions(ladder);
                        }, Effect.scoped),
                        { concurrency },
                    ),
                ),
            ),
            Stream.unwrap,
        );
    },
    mount: Effect.fn('Pdfjs.mount')(function* (
        container: HTMLDivElement,
        options: Pick<PDFViewerOptions, 'removePageBorders' | 'annotationMode' | 'annotationEditorMode'> &
            Pick<DocumentInitParameters, 'disableStream' | 'disableAutoFetch' | 'password' | 'enableXfa'> &
            Partial<Pick<PDFViewer, 'scrollMode' | 'spreadMode'>> & {
                readonly url: string;
                readonly initialPage?: number | undefined;
                readonly initialScale?: (typeof Snapshot.Type)['currentScaleValue'] | undefined;
                readonly text?: keyof typeof TEXT_LAYER | undefined;
                readonly gestures?: typeof Gestures.Type | undefined;
                readonly pan?: boolean | undefined;
            },
    ) {
        const { url, initialPage, initialScale = DEFAULTS.scale, text, scrollMode, spreadMode, disableStream, disableAutoFetch, password, enableXfa, gestures, pan = false, ...viewerOptions } = options;
        const unavailable = WebMediaError.from({ _tag: 'Unavailable' }, 'PDF viewer');
        const updates = yield* Effect.acquireRelease(Queue.make<typeof Event.Type, Cause.Done>(), Queue.shutdown);
        const session = yield* Effect.acquireRelease(Scope.make(), (scope) => Effect.forkDetach(Effect.exit(Scope.close(scope, Exit.void))));
        const [document, components] = yield* Effect.all([open({ url, disableStream, disableAutoFetch, password, enableXfa }, url).pipe(Scope.provide(session)), Effect.tryPromise({ try: () => import('pdfjs-dist/legacy/web/pdf_viewer.mjs'), catch: unavailable })], { concurrency: 'unbounded' });
        const labels = yield* Effect.tryPromise({ try: () => document.getPageLabels(), catch: WebMediaError.from({ _tag: 'Unreadable' }, 'PDF page labels') }).pipe(
            Effect.tapError(Effect.logWarning),
            Effect.orElseSucceed(() => null),
        );
        const pageLabels = Array.makeBy(document.numPages, (index) => pageLabel(labels, index).pipe(Option.getOrElse(() => `${index + 1}`)));
        const panning = yield* SubscriptionRef.make(pan);
        const eventBus = new components.EventBus();
        const linkService = new components.PDFLinkService({ eventBus, externalLinkTarget: components.LinkTarget.BLANK });
        const signal = yield* Effect.abortSignal;
        const settings: PDFViewerOptions & { readonly abortSignal: AbortSignal } = { container, eventBus, linkService, findController: new components.PDFFindController({ eventBus, linkService }), ...viewerOptions, textLayerMode: UndefinedOr.map(text, (mode) => TEXT_LAYER[mode]), abortSignal: signal };
        const viewer = yield* Effect.acquireRelease(
            Effect.sync(() => new components.PDFViewer(settings)),
            (created) => Effect.promise(() => Promise.allSettled([created.pagesPromise, document.getMetadata()])).pipe(Effect.andThen(Effect.sync(() => created.setDocument(null)))),
        ).pipe(Scope.provide(session));
        const ready = yield* Deferred.make<void>();
        const clampPage = (page: number) => Number.clamp(page, { minimum: 1, maximum: document.numPages });
        const begin = () =>
            Queue.offerAllUnsafe(
                updates,
                Result.try({
                    try: () => {
                        viewer.setPageLabels(labels);
                        Object.assign(viewer, Record.filter({ currentScaleValue: initialScale, scrollMode, spreadMode, currentPageNumber: UndefinedOr.map(initialPage, clampPage) }, Predicate.isNotUndefined));
                        return Option.toArray(decodeSnapshot(viewer)).map((snapshot) => Event.cases.Ready.make({ pageLabels, snapshot }));
                    },
                    catch: WebMediaError.from({ _tag: 'Unsupported' }, 'PDF viewer view'),
                }).pipe(Result.getOrElse(({ reason, message }) => [Event.cases.Failed.make({ reason, message })])),
            );
        const arrange = () => container.checkVisibility() && (Predicate.isNullish(viewer.currentScaleValue) ? begin() : Object.assign(viewer, { currentScaleValue: viewer.currentScaleValue }).update());
        yield* Deferred.await(ready).pipe(Effect.andThen(HtmlMount.size(container).pipe(Stream.runForEach(() => Effect.sync(arrange)))), Effect.forkScoped);
        yield* Option.fromUndefinedOr(gestures).pipe(
            Option.map(({ bounds = DEFAULTS.bounds, drawingDelay, ...gesture }) => {
                const delay = UndefinedOr.map(drawingDelay, Duration.toMillis);
                const scroll = (origin: Option.Option<{ readonly left: number; readonly top: number }>, { x, y }: { readonly x: number; readonly y: number }) => {
                    const start = Option.getOrElse(origin, () => ({ left: container.scrollLeft, top: container.scrollTop }));
                    container.scrollTo({ left: start.left - x, top: start.top - y, behavior: 'instant' });
                    return start;
                };
                return Effect.tryPromise({ try: () => import('@rasm/web-motion/gestures/pan-zoom'), catch: unavailable }).pipe(
                    Effect.flatMap(({ PanZoom }) =>
                        PanZoom.stream(container, { ...gesture, pan }, SubscriptionRef.changes(panning).pipe(Stream.map((isPanning) => ({ ...gesture, pan: isPanning })))).pipe(
                            Stream.runFoldEffect(
                                () => ({ start: Option.none<{ readonly left: number; readonly top: number }>(), zoom: Option.none<{ readonly target: number; readonly landed: number }>() }),
                                (state, event) =>
                                    Effect.sync(() =>
                                        PanZoom.Event.match(event, {
                                            Tapped: () => state,
                                            Previewed: ({ change }) => ({ ...state, start: Option.some(scroll(state.start, change.delta)) }),
                                            Cancelled: () => {
                                                scroll(state.start, { x: 0, y: 0 });
                                                return { ...state, start: Option.none() };
                                            },
                                            Committed: ({ change: { origin, factor, delta } }) => {
                                                scroll(state.start, delta);
                                                const current = viewer.currentScale;
                                                const baseScale = Option.filter(state.zoom, ({ landed }) => landed === current).pipe(
                                                    Option.map(({ target }) => target),
                                                    Option.getOrElse(() => current),
                                                );
                                                const target = factor === 1 ? current : Number.clamp(baseScale * factor, bounds);
                                                viewer.updateScale({ scaleFactor: target / current, origin: Array.zipWith(viewer.containerTopLeft.toReversed(), [origin.x + delta.x, origin.y + delta.y], Number.sum), drawingDelay: delay });
                                                return { start: Option.none(), zoom: factor === 1 ? state.zoom : Option.some({ target, landed: viewer.currentScale }) };
                                            },
                                        }),
                                    ),
                            ),
                            Effect.forkScoped,
                        ),
                    ),
                );
            }),
            Effect.transposeOption,
        );
        eventBus.on(
            'pagesinit',
            () => {
                Deferred.doneUnsafe(ready, Exit.void);
                arrange();
            },
            { signal },
        );
        yield* Effect.forEach(
            VIEW_CHANGED_EVENTS,
            (name) =>
                Effect.sync(() =>
                    eventBus.on(
                        name,
                        () =>
                            Queue.offerAllUnsafe(
                                updates,
                                Option.toArray(decodeSnapshot(viewer)).map((snapshot) => Event.cases.ViewChanged.make({ snapshot })),
                            ),
                        { signal },
                    ),
                ),
            { discard: true },
        );
        const statuses = new Map(Struct.keys(FIND_STATUSES).map((key) => [components.FindState[key], FIND_STATUSES[key]] as const));
        yield* Effect.forEach(
            FIND_EVENTS,
            (name) =>
                Effect.sync(() =>
                    eventBus.on(
                        name,
                        ({ matchesCount, state, rawQuery }: { readonly matchesCount: typeof MatchesCount.Type; readonly state?: number; readonly rawQuery?: string | readonly string[] | null }) => {
                            const [query = ''] = Array.ensure(rawQuery ?? '');
                            const status = statuses.get(state ?? -1);
                            Queue.offerAllUnsafe(updates, Option.toArray(Event.cases.FindUpdated.makeOption({ matchesCount, ...(status !== undefined && { progress: { query, status } }) })));
                        },
                        { signal },
                    ),
                ),
            { discard: true },
        );
        eventBus.on('pagerendered', ({ pageNumber, error }: { readonly pageNumber: number; readonly error: unknown }) => Queue.offerAllUnsafe(updates, Option.toArray(Event.cases.PageRendered.makeOption({ pageNumber, failed: !Predicate.isNullish(error) }))), { signal });
        linkService.setViewer(viewer);
        linkService.setDocument(document);
        viewer.setDocument(document);
        return {
            events: Stream.fromQueue(updates),
            dispatch: Function.flow(
                Action.match({
                    StepScale: ({ delta }) => Effect.sync(() => viewer.updateScale({ steps: delta })),
                    SetScale: ({ value }) => Effect.sync(() => Object.assign(viewer, { currentScaleValue: value })),
                    StepPage: ({ delta }) => Effect.sync(() => (delta > 0 ? viewer.nextPage() : viewer.previousPage())),
                    GoToPage: ({ page }) => Effect.sync(() => Object.assign(viewer, { currentPageNumber: clampPage(page) })),
                    Rotate: () => Effect.sync(() => Object.assign(viewer, { pagesRotation: viewer.pagesRotation + 90 })),
                    SetPan: (action) => SubscriptionRef.set(panning, action.pan),
                    SetEditor: ({ editor }) =>
                        encodeEditor(editor).pipe(
                            Effect.orDie,
                            Effect.flatMap((mode) => Effect.sync(() => Object.assign(viewer, { annotationEditorMode: { mode } }))),
                        ),
                    Find: ({ query, options: conditions, kind, previous }) =>
                        Effect.sync(() => {
                            const forms = spellings(query);
                            viewer.eventBus.dispatch('find', { source: viewer, query: forms.length === 1 ? query : forms, type: FIND_TYPES[kind], highlightAll: true, findPrevious: previous, ...conditions });
                        }),
                    CloseFind: () => Effect.sync(() => viewer.eventBus.dispatch('findbarclose', { source: viewer })),
                }),
                Effect.asVoid,
            ),
            save: Effect.tryPromise({ try: () => (document.annotationStorage.size > 0 ? document.saveDocument() : document.getData()).then((bytes) => new Uint8Array(bytes)), catch: WebMediaError.from({ _tag: 'Unavailable' }, url) }),
        };
    }),
    Action,
    Event,
    Snapshot,
    MatchesCount,
    FindOptions,
    FindStatus,
    ScaleValue,
    Editor,
    Gestures,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pdfjs };
