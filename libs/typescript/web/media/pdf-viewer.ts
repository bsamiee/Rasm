import 'pdfjs-dist';
import { Lucide } from '@rasm/web-ui/icons/lucide';
import { Gesture } from '@use-gesture/vanilla';
import { Array, type Cause, Effect, Option, Queue, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Field, Input, Toggle, Toolbar } from 'effect/ui/kit';
import { ArrowUpRight, ChevronLeft, ChevronRight, type IconNode, Minus, Plus, RotateCw } from 'lucide';
import type { DEFAULT_SCALE_VALUE, MAX_SCALE, MIN_SCALE, TextLayerMode } from 'pdfjs-dist/types/web/ui_utils.js';
import { EventBus, PDFFindController, PDFLinkService, PDFViewer } from 'pdfjs-dist/web/pdf_viewer.mjs';
import { MediaError } from '#/error';
import { PdfDocument } from '#/pdf-document';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEXT_LAYER_MODE = { DISABLE: 0, ENABLE: 1, ENABLE_PERMISSIONS: 2 } as const satisfies typeof TextLayerMode;
const SCALE_BOUNDS = { min: 0.1, max: 25 } as const satisfies { readonly min: typeof MIN_SCALE; readonly max: typeof MAX_SCALE };
const FIT_SCALES = { 'page-fit': 'Fit page', 'page-width': 'Fit width' } as const;
const DEFAULT_SCALE: typeof DEFAULT_SCALE_VALUE = 'auto';

// --- [MODELS] --------------------------------------------------------------------------

const ScaleValue = Schema.Union([Schema.Literals(['auto', 'page-actual', 'page-fit', 'page-height', 'page-width']), Schema.TemplateLiteral([Schema.Finite])]);
const MatchesCount = Schema.Struct({ current: Schema.Int, total: Schema.Int });
const ViewerSnapshot = Schema.Struct({ currentPageNumber: Schema.Int, currentScaleValue: ScaleValue });
const FoundEvent = Schema.Struct({ matchesCount: MatchesCount });

const ViewerAction = Schema.TaggedUnion({
    StepScale: { delta: Schema.Literals([-1, 1]) },
    SetScale: { value: ScaleValue },
    StepPage: { delta: Schema.Literals([-1, 1]) },
    GoToPage: { page: Schema.Int },
    Rotate: {},
    Find: { query: Schema.String, kind: Schema.Literals(['', 'again', 'highlightallchange']), findPrevious: Schema.optional(Schema.Boolean) },
    CloseFind: {},
});

const ViewerConfig = {
    url: Schema.String,
    initialPage: Schema.optional(Schema.Int),
    initialScale: Schema.optional(ScaleValue),
    textLayerMode: Schema.optional(Schema.Enum(TEXT_LAYER_MODE)),
    pinchDrawingDelayMs: Schema.optional(Schema.Finite),
};

const Phase = Schema.TaggedUnion({
    Loading: {},
    Ready: { pageLabels: Schema.Array(Schema.String) },
    Failed: { message: Schema.String },
});

const PdfViewerMessage = UiSchema.TaggedEnum({
    Ready: { pageLabels: Schema.Array(Schema.String), snapshot: ViewerSnapshot },
    ViewChanged: { snapshot: ViewerSnapshot },
    FindUpdated: { matchesCount: MatchesCount },
    Failed: { message: Schema.String },
    IssuedAction: { action: ViewerAction },
    ToggledPan: { pan: Schema.Boolean },
    ToggledFind: { open: Schema.Boolean },
    UpdatedQuery: { query: Schema.String },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const applyAction = (viewer: PDFViewer, action: typeof ViewerAction.Type): void => {
    ViewerAction.match(action, {
        StepScale: ({ delta }) => (delta > 0 ? viewer.increaseScale() : viewer.decreaseScale()),
        SetScale: ({ value }) => Object.assign(viewer, { currentScaleValue: value }),
        StepPage: ({ delta }) => (delta > 0 ? viewer.nextPage() : viewer.previousPage()),
        GoToPage: ({ page }) => Object.assign(viewer, { currentPageNumber: page }),
        Rotate: () => Object.assign(viewer, { pagesRotation: viewer.pagesRotation + 90 }),
        Find: ({ query, kind, findPrevious }) => viewer.eventBus.dispatch('find', { source: viewer, query, type: kind, highlightAll: true, ...(findPrevious === undefined ? {} : { findPrevious }) }),
        CloseFind: () => viewer.eventBus.dispatch('findbarclose', { source: viewer }),
    });
};

const issue = (action: typeof ViewerAction.Type) => PdfViewerMessage.IssuedAction({ action });

const disposeHandles = ({ gesture, resizeObserver, viewer }: { readonly gesture: Gesture; readonly resizeObserver: ResizeObserver; readonly viewer: PDFViewer }) =>
    Effect.sync(() => {
        gesture.destroy();
        resizeObserver.disconnect();
        viewer.setDocument(null);
    });

const MountPdfViewer = Mount.makeStream('PdfViewer', { args: { ...ViewerConfig, pan: Schema.Boolean, actionSeq: Schema.Int, action: Schema.NullOr(ViewerAction) } }, (container: HTMLDivElement, initialArgs, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const updates = yield* Effect.acquireRelease(Queue.make<typeof PdfViewerMessage.Type, Cause.Done>(), Queue.shutdown);
            const opened = yield* PdfDocument.open({ url: initialArgs.url }, initialArgs.url).pipe(Effect.result);
            if (Result.isFailure(opened)) {
                return Stream.succeed(PdfViewerMessage.Failed({ message: opened.failure.message }));
            }
            const document = opened.success;
            const rawLabels = yield* Effect.tryPromise({ try: () => document.getPageLabels(), catch: MediaError.of('Unreadable', 'PDF page labels') }).pipe(Effect.orElseSucceed(() => null));
            const pageLabels = Array.makeBy(document.numPages, (index) => (rawLabels?.[index] !== undefined && String.isNonEmpty(rawLabels[index]) ? rawLabels[index] : `${index + 1}`));
            const eventBus = new EventBus();
            const linkService = new PDFLinkService({ eventBus });
            const signal = yield* Effect.abortSignal;
            const runtime = { pan: initialArgs.pan, pinchDelay: initialArgs.pinchDrawingDelayMs, lastActionSeq: initialArgs.actionSeq };
            const viewerOptions: ConstructorParameters<typeof PDFViewer>[0] & { readonly abortSignal: AbortSignal } = {
                container,
                eventBus,
                linkService,
                findController: new PDFFindController({ eventBus, linkService }),
                ...(initialArgs.textLayerMode === undefined ? {} : { textLayerMode: initialArgs.textLayerMode }),
                abortSignal: signal,
            };
            const { viewer, resizeObserver } = yield* Effect.acquireRelease(
                Effect.sync(() => {
                    const mounted = new PDFViewer(viewerOptions);
                    const observer = new ResizeObserver(() => Object.assign(mounted, { currentScaleValue: mounted.currentScaleValue }).update());
                    const gesture = new Gesture(
                        container,
                        {
                            onDrag: ({ delta: [x, y] }) => {
                                if (runtime.pan) {
                                    mounted.panBy(x, y);
                                }
                            },
                            onPinch: ({ offset: [target], origin }) => {
                                if (runtime.pinchDelay !== undefined) {
                                    mounted.updateScale({ scaleFactor: target / mounted.currentScale, origin: [...origin], drawingDelay: runtime.pinchDelay });
                                }
                            },
                        },
                        { drag: { pointer: { touch: true } }, pinch: { from: () => [mounted.currentScale, 0], scaleBounds: SCALE_BOUNDS, pointer: { touch: true }, preventDefault: true }, eventOptions: { passive: false } },
                    );
                    return { viewer: mounted, resizeObserver: observer, gesture };
                }),
                disposeHandles,
            );
            const publish = (ready: boolean) => Option.map(Schema.decodeUnknownOption(ViewerSnapshot)(viewer), (snapshot) => Queue.offerUnsafe(updates, ready ? PdfViewerMessage.Ready({ pageLabels, snapshot }) : PdfViewerMessage.ViewChanged({ snapshot })));
            const onInit = () =>
                Result.match(
                    Result.try({
                        try: () => {
                            viewer.setPageLabels(rawLabels);
                            Object.assign(viewer, { currentScaleValue: initialArgs.initialScale ?? DEFAULT_SCALE, ...(initialArgs.initialPage === undefined ? {} : { currentPageNumber: initialArgs.initialPage }) });
                            resizeObserver.observe(container);
                        },
                        catch: MediaError.of('Unsupported', 'PDF viewer view'),
                    }),
                    { onSuccess: () => publish(true), onFailure: ({ message }) => Queue.offerUnsafe(updates, PdfViewerMessage.Failed({ message })) },
                );
            const onView = () => publish(false);
            const onFind = (event: unknown) => Option.map(Schema.decodeUnknownOption(FoundEvent)(event), ({ matchesCount }) => Queue.offerUnsafe(updates, PdfViewerMessage.FindUpdated({ matchesCount })));
            eventBus.on('pagesinit', onInit, { signal });
            for (const name of ['pagechanging', 'scalechanging']) {
                eventBus.on(name, onView, { signal });
            }
            for (const name of ['updatefindmatchescount', 'updatefindcontrolstate']) {
                eventBus.on(name, onFind, { signal });
            }
            linkService.setViewer(viewer);
            linkService.setDocument(document);
            viewer.setDocument(document);
            const syncNext = (next: typeof initialArgs) =>
                Effect.sync(() => {
                    runtime.pan = next.pan;
                    runtime.pinchDelay = next.pinchDrawingDelayMs;
                    if (next.actionSeq > runtime.lastActionSeq && next.action !== null) {
                        runtime.lastActionSeq = next.actionSeq;
                        applyAction(viewer, next.action);
                    }
                });
            yield* changes.pipe(Stream.runForEach(syncNext), Effect.forkScoped);
            return Stream.fromQueue(updates);
        }),
    ),
);

const matchStatus = (query: string, { current, total }: { readonly current: number; readonly total: number }): string => {
    if (query === '') {
        return 'Search text';
    }
    return total === 0 ? 'No matches' : `${current} of ${total}`;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const PdfViewer = Object.assign(
    Html.component({
        name: 'PdfViewer',
        props: Schema.Struct({ ...ViewerConfig, href: Schema.String, className: Schema.optional(Schema.String), controlsClass: Schema.optional(Schema.String), stageClass: Schema.optional(Schema.String) }),
        model: Schema.Struct({ phase: Phase, currentPageNumber: Schema.Int, currentScaleValue: ScaleValue, pan: Schema.Boolean, findOpen: Schema.Boolean, query: Schema.String, matchesCount: MatchesCount, actionSeq: Schema.Int, action: Schema.NullOr(ViewerAction) }),
        message: PdfViewerMessage,
    }).make({
        init: ($) => ({ phase: { _tag: 'Loading' as const }, currentPageNumber: $.props.initialPage ?? 1, currentScaleValue: $.props.initialScale ?? DEFAULT_SCALE, pan: false, findOpen: false, query: '', matchesCount: { current: 0, total: 0 }, actionSeq: 0, action: null }),
        update: {
            Ready: ($, { pageLabels, snapshot }) => $.evolve({ phase: { _tag: 'Ready' as const, pageLabels }, ...snapshot }),
            ViewChanged: ($, { snapshot }) => $.evolve(snapshot),
            FindUpdated: ($, { matchesCount }) => $.evolve({ matchesCount }),
            Failed: ($, { message }) => $.evolve({ phase: { _tag: 'Failed' as const, message } }),
            IssuedAction: ($, { action }) => $.evolve({ actionSeq: $.model.actionSeq + 1, action }),
            ToggledPan: ($, { pan }) => $.evolve({ pan }),
            ToggledFind: ($, { open }) => $.evolve({ findOpen: open, actionSeq: $.model.actionSeq + 1, action: open ? { _tag: 'Find' as const, query: $.model.query, kind: 'highlightallchange' as const } : { _tag: 'CloseFind' as const } }),
            UpdatedQuery: ($, { query }) => $.evolve({ query, actionSeq: $.model.actionSeq + 1, action: { _tag: 'Find' as const, query, kind: '' as const } }),
        },
        view: (h, model) => {
            const { props } = h;
            const iconBtn = (label: string, icon: IconNode, action: typeof ViewerAction.Type, disabled = false) =>
                Button(h, { props: { disabled }, onPress: issue(action) })
                    .attr('aria-label', label)
                    .children(Lucide(h, icon, { size: 16 }));
            const controls = Phase.match(model.phase, {
                Loading: () => undefined,
                Failed: ({ message }) => h.p.attr('role', 'alert').children(message),
                Ready: ({ pageLabels }) =>
                    h.div.class(props.controlsClass).children(
                        Toolbar(h, {
                            key: 'zoom-toolbar',
                            props: { items: [{ value: 'zoom-out' }, { value: 'page-fit' }, { value: 'page-width' }, { value: 'zoom-in' }] },
                            view: (tb) =>
                                tb
                                    .root(h.div)
                                    .attr('aria-label', 'Zoom')
                                    .children(
                                        Button(h, { element: tb.button({ element: h.button.key('zoom-out'), value: 'zoom-out' }), onPress: issue({ _tag: 'StepScale', delta: -1 }) })
                                            .attr('aria-label', 'Zoom out')
                                            .children(Lucide(h, Minus, { size: 16 })),
                                        ...Record.collect(FIT_SCALES, (scale, label) => Toggle(h, { element: tb.button({ element: h.button.key(scale), value: scale }), props: { pressed: model.currentScaleValue === scale }, onToggle: () => issue({ _tag: 'SetScale', value: scale }) }).children(label)),
                                        Button(h, { element: tb.button({ element: h.button.key('zoom-in'), value: 'zoom-in' }), onPress: issue({ _tag: 'StepScale', delta: 1 }) })
                                            .attr('aria-label', 'Zoom in')
                                            .children(Lucide(h, Plus, { size: 16 })),
                                    ),
                        }),
                        h.a.attrs({ href: `${props.href}#page=${model.currentPageNumber}`, rel: 'noreferrer', target: '_blank' }).children('Original', Lucide(h, ArrowUpRight, { size: 16 })),
                        h.div.attrs({ role: 'group', 'aria-label': 'Pages' }).children(
                            iconBtn('Previous page', ChevronLeft, { _tag: 'StepPage', delta: -1 }, model.currentPageNumber <= 1),
                            h.select
                                .attr('aria-label', 'Page')
                                .value(`${model.currentPageNumber}`)
                                .on('change', ({ value }) => issue({ _tag: 'GoToPage', page: Number(value) }))
                                .children(
                                    pageLabels.map((label, index) =>
                                        h.option
                                            .key(`${index + 1}`)
                                            .attr('value', `${index + 1}`)
                                            .children(label),
                                    ),
                                ),
                            iconBtn('Next page', ChevronRight, { _tag: 'StepPage', delta: 1 }, model.currentPageNumber >= pageLabels.length),
                        ),
                        h.details(
                            h.summary('Tools'),
                            Toolbar(h, {
                                key: 'view-options-toolbar',
                                props: { items: [{ value: 'pan' }, { value: 'rotate' }] },
                                view: (tb) =>
                                    tb
                                        .root(h.div)
                                        .attr('aria-label', 'View options')
                                        .children(
                                            Toggle(h, { element: tb.button({ element: h.button.key('pan'), value: 'pan' }), props: { pressed: model.pan }, onToggle: ({ pressed }) => PdfViewerMessage.ToggledPan({ pan: pressed }) }).children('Pan'),
                                            Button(h, { element: tb.button({ element: h.button.key('rotate'), value: 'rotate' }), onPress: issue({ _tag: 'Rotate' }) }).children(Lucide(h, RotateCw, { size: 16 }), 'Rotate view'),
                                        ),
                            }),
                            h.p('Select text to copy. Drag with Pan on or press arrow keys on focused page to move'),
                        ),
                        h.details
                            .open(model.findOpen)
                            .on('toggle', ({ open }) => PdfViewerMessage.ToggledFind({ open }))
                            .children(
                                h.summary('Find'),
                                h.div(
                                    Field(h, {
                                        key: 'pdf-find-field',
                                        props: { filled: String.isNonEmpty(model.query) },
                                        view: (field) =>
                                            field.root(h.div).children(
                                                field.label(h.label).children('Find in document'),
                                                Input(h, { element: field.control(h.input), props: { value: model.query }, onUpdate: ({ value }) => PdfViewerMessage.UpdatedQuery({ query: value }) })
                                                    .attr('type', 'search')
                                                    .on('keydown', ({ key, shift }) => (key === 'Enter' ? issue({ _tag: 'Find', query: model.query, kind: 'again', findPrevious: shift }) : undefined), { preventDefault: true }),
                                            ),
                                    }),
                                    Button(h, { props: { disabled: model.query === '' }, onPress: PdfViewerMessage.UpdatedQuery({ query: '' }) }).children('Clear'),
                                    iconBtn('Previous match', ChevronLeft, { _tag: 'Find', query: model.query, kind: 'again', findPrevious: true }, model.matchesCount.total === 0),
                                    iconBtn('Next match', ChevronRight, { _tag: 'Find', query: model.query, kind: 'again' }, model.matchesCount.total === 0),
                                    h.output(matchStatus(model.query, model.matchesCount)),
                                ),
                            ),
                    ),
            });
            return h.div.class(props.className).children(
                controls,
                h.div
                    .class(props.stageClass)
                    .attr('data-pan', model.pan ? '' : undefined)
                    .on('dblclick', () => (model.pan ? issue({ _tag: 'StepScale', delta: 1 }) : undefined))
                    .onMount(MountPdfViewer({ ...Struct.pick(props, Struct.keys(ViewerConfig)), pan: model.pan, actionSeq: model.actionSeq, action: model.action }))
                    .children(h.div.class('pdfViewer')),
            );
        },
    }),
    { TextLayerMode: TEXT_LAYER_MODE },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfViewer };
