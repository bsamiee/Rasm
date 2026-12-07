import { Gesture } from '@use-gesture/vanilla';
import { Array, type Cause, Data, Effect, FiberSet, Function, Match, Option, Predicate, Queue, Record, Ref, Result, Schema, Stream, String, Struct, type Types } from 'effect';
import { Atom } from 'effect/reactivity';
import { getDocument, PasswordException, PDFDataRangeTransport, PDFWorker, ResponseException } from 'pdfjs-dist';
import type { PDFViewerOptions } from 'pdfjs-dist/types/web/pdf_viewer.js';
import type { TextLayerMode } from 'pdfjs-dist/types/web/ui_utils.js';
import { EventBus, PDFFindController, PDFLinkService, PDFViewer } from 'pdfjs-dist/web/pdf_viewer.mjs';
import { MediaError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Source = NonNullable<Parameters<typeof getDocument>[0]>;
type ScaleValue = Snapshot['currentScaleValue'];
type PdfAction = Data.TaggedEnum<{
    readonly StepScale: { readonly delta: -1 | 1 };
    readonly SetScale: { readonly value: ScaleValue };
    readonly StepPage: { readonly delta: -1 | 1 };
    readonly GoToPage: { readonly page: number };
    readonly Rotate: object;
    readonly SetPan: { readonly pan: boolean };
    readonly Find: { readonly query: string; readonly kind: '' | 'again' | 'highlightallchange'; readonly findPrevious?: boolean | undefined };
    readonly CloseFind: object;
}>;
type PdfEvent = Data.TaggedEnum<{
    readonly Ready: { readonly pageLabels: readonly string[]; readonly snapshot: Snapshot };
    readonly ViewChanged: { readonly snapshot: Snapshot };
    readonly FindUpdated: { readonly matchesCount: MatchesCount };
    readonly PageRendered: { readonly pageNumber: number; readonly failed: boolean };
    readonly Failed: { readonly reason: MediaError['reason']; readonly message: string };
}>;
type MountOptions = Pick<PDFViewerOptions, 'textLayerMode' | 'removePageBorders' | 'annotationMode' | 'annotationEditorMode'> & {
    readonly url: string;
    readonly initialPage?: number | undefined;
    readonly initialScale?: ScaleValue | undefined;
    readonly scrollMode?: number | undefined;
    readonly spreadMode?: number | undefined;
    readonly disableStream?: boolean | undefined;
    readonly disableAutoFetch?: boolean | undefined;
    readonly gestures?: boolean | undefined;
    readonly pan?: boolean | undefined;
    readonly pinchDrawingDelayMs?: number | undefined;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const ASSETS = { path: 'pdfjs', directories: { cMapUrl: 'cmaps', iccUrl: 'iccs', standardFontDataUrl: 'standard_fonts', wasmUrl: 'wasm' } as const satisfies { readonly [K in keyof Source]?: string } } as const;
const TEXT_LAYER_MODE = { DISABLE: 0, ENABLE: 1, ENABLE_PERMISSIONS: 2 } as const satisfies typeof TextLayerMode;
const SCALE_BOUNDS = { min: 0.1, max: 25 } as const;
const DEFAULT_SCALE = 'auto' as const;

// --- [MODELS] --------------------------------------------------------------------------

const ScaleValue = Schema.Union([Schema.Literals(['auto', 'page-actual', 'page-fit', 'page-height', 'page-width']), Schema.TemplateLiteral([Schema.Finite])]);
class MatchesCount extends Schema.Opaque<MatchesCount>()(Schema.Struct({ current: Schema.Int, total: Schema.Int })) {}
class Snapshot extends Schema.Opaque<Snapshot>()(Schema.Struct({ currentPageNumber: Schema.Int, currentScaleValue: ScaleValue })) {}
class FoundPayload extends Schema.Opaque<FoundPayload>()(Schema.Struct({ matchesCount: MatchesCount })) {}
class PageRenderedPayload extends Schema.Opaque<PageRenderedPayload>()(Schema.Struct({ pageNumber: Schema.Int, error: Schema.Unknown })) {}
const Action = Data.taggedEnum<PdfAction>();
const Event = Data.taggedEnum<PdfEvent>();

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

const whenSome = <A>(option: Option.Option<A>, run: (value: A) => void): void => Option.match(option, { onNone: Function.constVoid, onSome: run });
const defined = <T extends Record.ReadonlyRecord<string, unknown>>(input: T) => Record.filter(input, Predicate.isNotUndefined);

const open = Effect.fn('Pdf.open')(function* (source: Source, subject: string) {
    const shared = yield* Atom.getResult(worker);
    const directories = Record.map(ASSETS.directories, (directory) => `${import.meta.env.BASE_URL}${ASSETS.path}/${directory}/`);
    const task = yield* Effect.acquireRelease(
        Effect.sync(() => getDocument({ ...directories, ...source, worker: shared })),
        (loading) => Effect.promise(() => loading.destroy()),
    );
    return yield* Effect.tryPromise({
        try: () => task.promise,
        catch: Match.type<unknown>().pipe(
            Match.when(Match.instanceOf(PasswordException), MediaError.of({ _tag: 'Protected' }, subject)),
            Match.when((cause: unknown) => cause instanceof ResponseException && cause.missing === true, MediaError.of({ _tag: 'Missing' }, subject)),
            Match.when(Match.instanceOf(ResponseException), MediaError.of({ _tag: 'Unavailable' }, subject)),
            Match.orElse(MediaError.of({ _tag: 'Unreadable' }, subject)),
        ),
    });
});

const pages = Effect.fn('Pdf.pages')(function* (file: File, { concurrency }: { readonly concurrency: Types.Concurrency }) {
    const unreadable = MediaError.of({ _tag: 'Unreadable' }, file.name);
    const fetches = yield* FiberSet.make<void, MediaError>();
    const fetchRange = yield* FiberSet.runtime(fetches)();
    const range: PDFDataRangeTransport = Object.assign(new PDFDataRangeTransport(file.size, null), {
        requestDataRange: (begin: number, end: number) => fetchRange(Effect.tryPromise({ try: () => file.slice(begin, end).bytes(), catch: unreadable }).pipe(Effect.flatMap((chunk) => Effect.sync(() => range.onDataRange(begin, chunk))))),
    });
    const failed = fetches.pipe(FiberSet.join, Effect.andThen(Effect.interrupt));
    const document = yield* Effect.raceFirst(open({ range, disableAutoFetch: true, disableStream: true }, file.name), failed);
    const [labels, proxies] = yield* Effect.raceFirst(
        Effect.all([Effect.tryPromise({ try: () => document.getPageLabels(), catch: unreadable }), Effect.forEach(Array.range(1, document.numPages), (number) => Effect.tryPromise({ try: () => document.getPage(number), catch: unreadable }), { concurrency })], { concurrency: 'unbounded' }),
        failed,
    );
    return Array.map(proxies, (page, index) => ({
        ...Struct.pick(page.getViewport({ scale: 1 }), ['width', 'height']),
        ...Array.get(labels ?? [], index).pipe(
            Option.filter(String.isNonEmpty),
            Option.map((label) => ({ label })),
            Option.getOrUndefined,
        ),
    }));
}, Effect.scoped);

const applyAction = (viewer: PDFViewer, panRef: Ref.Ref<boolean>, action: PdfAction): Effect.Effect<void> =>
    Action.$match(action, {
        StepScale: ({ delta }) => Effect.sync(() => (delta > 0 ? viewer.increaseScale() : viewer.decreaseScale())),
        SetScale: ({ value }) => Effect.sync(() => Object.assign(viewer, { currentScaleValue: value })),
        StepPage: ({ delta }) => Effect.sync(() => (delta > 0 ? viewer.nextPage() : viewer.previousPage())),
        GoToPage: ({ page }) => Effect.sync(() => Object.assign(viewer, { currentPageNumber: page })),
        Rotate: () => Effect.sync(() => Object.assign(viewer, { pagesRotation: viewer.pagesRotation + 90 })),
        SetPan: ({ pan }) => Ref.set(panRef, pan),
        Find: ({ query, kind, findPrevious }) => Effect.sync(() => viewer.eventBus.dispatch('find', { source: viewer, query, type: kind, highlightAll: true, ...defined({ findPrevious }) })),
        CloseFind: () => Effect.sync(() => viewer.eventBus.dispatch('findbarclose', { source: viewer })),
    });

const mount = Effect.fn('Pdf.mount')(function* (container: HTMLDivElement, options: MountOptions) {
    const updates = yield* Effect.acquireRelease(Queue.make<PdfEvent, Cause.Done>(), Queue.shutdown);
    const document = yield* open({ url: options.url, ...defined({ disableStream: options.disableStream, disableAutoFetch: options.disableAutoFetch }) }, options.url);
    const rawLabels = yield* Effect.tryPromise({ try: () => document.getPageLabels(), catch: MediaError.of({ _tag: 'Unreadable' }, 'PDF page labels') }).pipe(Effect.orElseSucceed(() => null));
    const pageLabels = Array.makeBy(document.numPages, (index) =>
        Array.get(rawLabels ?? [], index).pipe(
            Option.filter(String.isNonEmpty),
            Option.getOrElse(() => `${index + 1}`),
        ),
    );
    const panRef = yield* Ref.make(options.pan ?? false);
    const eventBus = new EventBus();
    const linkService = new PDFLinkService({ eventBus });
    const signal = yield* Effect.abortSignal;
    const viewerOptions: PDFViewerOptions & { readonly abortSignal: AbortSignal } = {
        container,
        eventBus,
        linkService,
        findController: new PDFFindController({ eventBus, linkService }),
        ...defined(Struct.pick(options, ['textLayerMode', 'removePageBorders', 'annotationMode', 'annotationEditorMode'])),
        abortSignal: signal,
    };
    const { viewer, resizeObserver } = yield* Effect.acquireRelease(
        Effect.sync(() => {
            const mounted = new PDFViewer(viewerOptions);
            const observer = new ResizeObserver(() => Object.assign(mounted, { currentScaleValue: mounted.currentScaleValue }).update());
            const gesture =
                options.gestures === false
                    ? undefined
                    : new Gesture(
                          container,
                          {
                              onDrag: ({ delta: [x, y] }) => whenSome(Option.liftPredicate(panRef, Ref.getUnsafe), () => mounted.panBy(x, y)),
                              onPinch: ({ offset: [target], origin }) => mounted.updateScale({ scaleFactor: target / mounted.currentScale, origin: [...origin], ...defined({ drawingDelay: options.pinchDrawingDelayMs }) }),
                          },
                          { drag: { pointer: { touch: true } }, pinch: { from: () => [mounted.currentScale, 0], scaleBounds: SCALE_BOUNDS, pointer: { touch: true }, preventDefault: true }, eventOptions: { passive: false } },
                      );
            return { viewer: mounted, resizeObserver: observer, gesture };
        }),
        ({ gesture, resizeObserver: observer, viewer: mounted }) =>
            Effect.sync(() => {
                gesture?.destroy();
                observer.disconnect();
                mounted.setDocument(null);
            }),
    );
    const offer = (event: PdfEvent): void => {
        Queue.offerUnsafe(updates, event);
    };
    const publish = (ready: boolean) => whenSome(Schema.decodeUnknownOption(Snapshot)(viewer), (snapshot) => offer(ready ? Event.Ready({ pageLabels, snapshot }) : Event.ViewChanged({ snapshot })));
    const onFind = (payload: unknown) => whenSome(Schema.decodeUnknownOption(FoundPayload)(payload), ({ matchesCount }) => offer(Event.FindUpdated({ matchesCount })));
    const initView = () => {
        viewer.setPageLabels(rawLabels);
        Object.assign(viewer, { currentScaleValue: options.initialScale ?? DEFAULT_SCALE, ...defined({ scrollMode: options.scrollMode, spreadMode: options.spreadMode, currentPageNumber: options.initialPage }) });
        resizeObserver.observe(container);
    };
    eventBus.on('pagesinit', () => Result.match(Result.try({ try: initView, catch: MediaError.of({ _tag: 'Unsupported' }, 'PDF viewer view') }), { onSuccess: () => publish(true), onFailure: ({ reason, message }) => offer(Event.Failed({ reason, message })) }), { signal });
    ['pagechanging', 'scalechanging'].forEach((name) => eventBus.on(name, () => publish(false), { signal }));
    ['updatefindmatchescount', 'updatefindcontrolstate'].forEach((name) => eventBus.on(name, onFind, { signal }));
    eventBus.on('pagerendered', (payload: unknown) => whenSome(Schema.decodeUnknownOption(PageRenderedPayload)(payload), ({ pageNumber, error }) => offer(Event.PageRendered({ pageNumber, failed: !Predicate.isNullish(error) }))), { signal });
    linkService.setViewer(viewer);
    linkService.setDocument(document);
    viewer.setDocument(document);
    return { events: Stream.fromQueue(updates), dispatch: (action: PdfAction) => applyAction(viewer, panRef, action) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const document = Atom.family((source: Source & { readonly url: string | URL }) => Atom.make(open(source, `${source.url}`)));
const Pdf = { document, open, pages, mount, Action, Event, Snapshot, MatchesCount, ScaleValue, TextLayerMode: TEXT_LAYER_MODE, defaultScale: DEFAULT_SCALE } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pdf };
