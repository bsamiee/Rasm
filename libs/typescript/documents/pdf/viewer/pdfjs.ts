import { Array, Boolean, type Cause, Effect, FiberSet, Function, Match, Option, Predicate, Queue, Record, Ref, Result, Schema, Stream, String, Struct, type Types } from 'effect';
import { Atom } from 'effect/reactivity';
import { getDocument, PasswordException, PDFDataRangeTransport, PDFWorker, ResponseException } from 'pdfjs-dist';
import type { DocumentInitParameters } from 'pdfjs-dist/types/src/display/api.js';
import type { PDFViewerOptions } from 'pdfjs-dist/types/web/pdf_viewer.js';
import type { PDFViewer } from 'pdfjs-dist/web/pdf_viewer.mjs';
import { PdfError } from '#/errors';
import { PdfjsAssets } from '#/viewer/assets';

// --- [CONSTANTS] -----------------------------------------------------------------------

const defaultScale = 'auto';

// --- [MODELS] --------------------------------------------------------------------------

const ScaleValue = Schema.Union([Schema.Literals(['auto', 'page-actual', 'page-fit', 'page-height', 'page-width']), Schema.TemplateLiteral([Schema.Finite])]);
class MatchesCount extends Schema.Opaque<MatchesCount>()(Schema.Struct({ current: Schema.Int, total: Schema.Int })) {}
class Snapshot extends Schema.Opaque<Snapshot>()(Schema.Struct({ currentPageNumber: Schema.Int, currentScaleValue: ScaleValue })) {}
const Action = Schema.TaggedUnion({
    StepScale: { delta: Schema.Literals([-1, 1]) },
    SetScale: { value: ScaleValue },
    StepPage: { delta: Schema.Literals([-1, 1]) },
    GoToPage: { page: Schema.Int },
    Rotate: {},
    SetPan: { pan: Schema.Boolean },
    Find: { query: Schema.String, kind: Schema.Literals(['', 'again', 'highlightallchange']), findPrevious: Schema.optional(Schema.Boolean) },
    CloseFind: {},
});
const Event = Schema.TaggedUnion({
    Ready: { pageLabels: Schema.Array(Schema.String), snapshot: Snapshot },
    ViewChanged: { snapshot: Snapshot },
    FindUpdated: { matchesCount: MatchesCount },
    PageRendered: { pageNumber: Schema.Int, failed: Schema.Boolean },
    Failed: { reason: PdfError.fields.reason, message: Schema.String },
});

// --- [SERVICES] ------------------------------------------------------------------------

const worker = Atom.make(
    Effect.acquireRelease(
        Effect.sync(() => PDFWorker.create({ port: new Worker(new URL('pdfjs-dist/build/pdf.worker.min.mjs', import.meta.url), { type: 'module' }) })),
        (created) =>
            Effect.sync(() => {
                created.port.terminate();
                created.destroy();
            }),
    ),
).pipe(Atom.keepAlive);

// --- [OPERATIONS] ----------------------------------------------------------------------

const pageLabel = (labels: readonly string[] | null, index: number) => Array.get(labels ?? [], index).pipe(Option.filter(String.isNonEmpty));

const open = Effect.fn('Pdf.open')(function* (source: DocumentInitParameters, subject: string) {
    const shared = yield* Atom.getResult(worker);
    const task = yield* Effect.acquireRelease(
        Effect.sync(() => getDocument({ ...Record.map(PdfjsAssets.folders, (folder) => `${import.meta.env.BASE_URL}${PdfjsAssets.base}/${folder}/`), ...source, worker: shared })),
        (loading) => Effect.promise(() => loading.destroy()),
    );
    return yield* Effect.tryPromise({
        try: () => task.promise,
        catch: Match.type<unknown>().pipe(
            Match.when(Match.instanceOf(PasswordException), PdfError.of({ _tag: 'PasswordRequired' }, subject)),
            Match.when((cause: unknown) => cause instanceof ResponseException && cause.missing === true, PdfError.of({ _tag: 'Missing' }, subject)),
            Match.when(Match.instanceOf(ResponseException), PdfError.of({ _tag: 'Unavailable' }, subject)),
            Match.orElse(PdfError.of({ _tag: 'Malformed' }, subject)),
        ),
    });
});

const pages = Effect.fn('Pdf.pages')(function* (file: File, { concurrency }: { readonly concurrency: Types.Concurrency }) {
    const malformed = PdfError.of({ _tag: 'Malformed' }, file.name);
    const fetches = yield* FiberSet.make<void, PdfError>();
    const fetchRange = yield* FiberSet.runtime(fetches)();
    const range: PDFDataRangeTransport = Object.assign(new PDFDataRangeTransport(file.size, null), {
        requestDataRange: (begin: number, end: number) => fetchRange(Effect.tryPromise({ try: () => file.slice(begin, end).bytes(), catch: PdfError.of({ _tag: 'Unavailable' }, file.name) }).pipe(Effect.flatMap((chunk) => Effect.sync(() => range.onDataRange(begin, chunk))))),
    });
    const failed = fetches.pipe(FiberSet.join, Effect.andThen(Effect.interrupt));
    const document = yield* Effect.raceFirst(open({ range, disableAutoFetch: true, disableStream: true }, file.name), failed);
    const [labels, proxies] = yield* Effect.raceFirst(
        Effect.all([Effect.tryPromise({ try: () => document.getPageLabels(), catch: malformed }), Effect.forEach(Array.range(1, document.numPages), (number) => Effect.tryPromise({ try: () => document.getPage(number), catch: malformed }), { concurrency })], { concurrency: 'unbounded' }),
        failed,
    );
    return Array.map(proxies, (page, index) => ({
        ...Struct.pick(page.getViewport({ scale: 1 }), ['width', 'height']),
        ...pageLabel(labels, index).pipe(
            Option.map((label) => ({ label })),
            Option.getOrUndefined,
        ),
    }));
}, Effect.scoped);

const mount = Effect.fn('Pdf.mount')(function* (
    container: HTMLDivElement,
    options: Pick<PDFViewerOptions, 'textLayerMode' | 'removePageBorders' | 'annotationMode' | 'annotationEditorMode'> &
        Pick<DocumentInitParameters, 'disableStream' | 'disableAutoFetch'> &
        Partial<Pick<PDFViewer, 'scrollMode' | 'spreadMode'>> & {
            readonly url: string;
            readonly initialPage?: number | undefined;
            readonly initialScale?: Snapshot['currentScaleValue'] | undefined;
            readonly gestures?: boolean | undefined;
            readonly pan?: boolean | undefined;
            readonly pinchDrawingDelayMs?: number | undefined;
        },
) {
    const { url, initialPage, initialScale = defaultScale, scrollMode, spreadMode, disableStream, disableAutoFetch, gestures = true, pan = false, pinchDrawingDelayMs, ...viewerOptions } = options;
    const unavailable = PdfError.of({ _tag: 'Unavailable' }, 'PDF viewer');
    const updates = yield* Effect.acquireRelease(Queue.make<typeof Event.Type, Cause.Done>(), Queue.shutdown);
    const [document, components] = yield* Effect.all([open({ url, disableStream, disableAutoFetch }, url), Effect.tryPromise({ try: () => import('pdfjs-dist/web/pdf_viewer.mjs'), catch: unavailable })], { concurrency: 'unbounded' });
    const labels = yield* Effect.tryPromise({ try: () => document.getPageLabels(), catch: PdfError.of({ _tag: 'Malformed' }, 'PDF page labels') }).pipe(Effect.orElseSucceed(() => null));
    const pageLabels = Array.makeBy(document.numPages, (index) => pageLabel(labels, index).pipe(Option.getOrElse(() => `${index + 1}`)));
    const panRef = yield* Ref.make(pan);
    const eventBus = new components.EventBus();
    const linkService = new components.PDFLinkService({ eventBus });
    const signal = yield* Effect.abortSignal;
    const settings: PDFViewerOptions & { readonly abortSignal: AbortSignal } = { container, eventBus, linkService, findController: new components.PDFFindController({ eventBus, linkService }), ...viewerOptions, abortSignal: signal };
    const viewer = yield* Effect.acquireRelease(
        Effect.sync(() => new components.PDFViewer(settings)),
        (created) => Effect.sync(() => created.setDocument(null)),
    );
    const resizeObserver = yield* Effect.acquireRelease(
        Effect.sync(() => new ResizeObserver(() => Object.assign(viewer, { currentScaleValue: viewer.currentScaleValue }).update())),
        (observer) => Effect.sync(() => observer.disconnect()),
    );
    yield* Effect.tryPromise({ try: () => import('@use-gesture/vanilla'), catch: unavailable }).pipe(
        Effect.flatMap(({ Gesture }) =>
            Effect.acquireRelease(
                Effect.sync(
                    () =>
                        new Gesture(
                            container,
                            {
                                onDrag: ({ delta: [x, y] }) => Boolean.match(Ref.getUnsafe(panRef), { onFalse: Function.constVoid, onTrue: () => viewer.panBy(x, y) }),
                                onPinch: ({ offset: [target], origin }) => viewer.updateScale({ scaleFactor: target / viewer.currentScale, origin: [...origin], drawingDelay: pinchDrawingDelayMs }),
                            },
                            { drag: { pointer: { touch: true } }, pinch: { from: () => [viewer.currentScale, 0], scaleBounds: { min: 0.1, max: 25 }, pointer: { touch: true }, preventDefault: true }, eventOptions: { passive: false } },
                        ),
                ),
                (gesture) => Effect.sync(() => gesture.destroy()),
            ),
        ),
        Effect.when(Effect.succeed(gestures)),
    );
    eventBus.on(
        'pagesinit',
        () =>
            Queue.offerAllUnsafe(
                updates,
                Result.try({
                    try: () => {
                        viewer.setPageLabels(labels);
                        Object.assign(viewer, Record.filter({ currentScaleValue: initialScale, scrollMode, spreadMode, currentPageNumber: initialPage }, Predicate.isNotUndefined));
                        resizeObserver.observe(container);
                        return Option.toArray(Schema.decodeUnknownOption(Snapshot)(viewer)).map((snapshot) => Event.cases.Ready.make({ pageLabels, snapshot }));
                    },
                    catch: PdfError.of({ _tag: 'Engine', engine: 'pdfjs' }, 'PDF viewer view'),
                }).pipe(Result.getOrElse(({ reason, message }) => [Event.cases.Failed.make({ reason, message })])),
            ),
        { signal },
    );
    const onViewChange = () =>
        Queue.offerAllUnsafe(
            updates,
            Option.toArray(Schema.decodeUnknownOption(Snapshot)(viewer)).map((snapshot) => Event.cases.ViewChanged.make({ snapshot })),
        );
    eventBus.on('pagechanging', onViewChange, { signal });
    eventBus.on('scalechanging', onViewChange, { signal });
    ['updatefindmatchescount', 'updatefindcontrolstate'].forEach((name) => eventBus.on(name, ({ matchesCount }: { readonly matchesCount: MatchesCount }) => Queue.offerAllUnsafe(updates, Option.toArray(Event.cases.FindUpdated.makeOption({ matchesCount }))), { signal }));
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
                GoToPage: ({ page }) => Effect.sync(() => Object.assign(viewer, { currentPageNumber: page })),
                Rotate: () => Effect.sync(() => Object.assign(viewer, { pagesRotation: viewer.pagesRotation + 90 })),
                SetPan: (action) => Ref.set(panRef, action.pan),
                Find: ({ query, kind, findPrevious }) => Effect.sync(() => viewer.eventBus.dispatch('find', { source: viewer, query, type: kind, highlightAll: true, findPrevious })),
                CloseFind: () => Effect.sync(() => viewer.eventBus.dispatch('findbarclose', { source: viewer })),
            }),
            Effect.asVoid,
        ),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pdf = { document: Atom.family((source: DocumentInitParameters & { readonly url: string | URL }) => Atom.make(open(source, `${source.url}`))), open, pages, mount, Action, Event, Snapshot, MatchesCount, ScaleValue, TextLayerMode: { DISABLE: 0, ENABLE: 1, ENABLE_PERMISSIONS: 2 }, defaultScale } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pdf };
