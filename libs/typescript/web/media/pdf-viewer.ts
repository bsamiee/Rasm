import 'pdfjs-dist';
import { Lucide } from '@rasm/web-ui/icons/lucide';
import { DragGesture, PinchGesture } from '@use-gesture/vanilla';
import { Array, type Cause, Effect, Match, Option, Predicate, Queue, Record, Result, Schema, Stream, String } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Field, Input, Toggle, Toolbar } from 'effect/ui/kit';
import { ArrowUpRight, ChevronLeft, ChevronRight, Minus, Plus, RotateCw } from 'lucide';
import type { DEFAULT_SCALE_VALUE, MAX_SCALE, MIN_SCALE, TextLayerMode } from 'pdfjs-dist/types/web/ui_utils.js';
import { EventBus, FindState, PDFFindController, PDFLinkService, PDFViewer, ScrollMode, SpreadMode } from 'pdfjs-dist/web/pdf_viewer.mjs';
import { MediaError } from '#/error';
import { PdfDocument } from '#/pdf-document';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROTATIONS = { UPRIGHT: 0, CLOCKWISE: 90, INVERTED: 180, COUNTERCLOCKWISE: 270 } as const;
const TEXT_LAYER_MODE = { DISABLE: 0, ENABLE: 1, ENABLE_PERMISSIONS: 2 } as const satisfies typeof TextLayerMode;
const SCALE_BOUNDS = { min: 0.1, max: 25 } as const satisfies { readonly min: typeof MIN_SCALE; readonly max: typeof MAX_SCALE };
const FIT_SCALES = { 'page-fit': 'Fit page', 'page-width': 'Fit width' } as const;
const DEFAULT_SCALE: typeof DEFAULT_SCALE_VALUE = 'auto';

// --- [MODELS] --------------------------------------------------------------------------

const ScaleValue = Schema.Union([Schema.Literals(['auto', 'page-actual', 'page-fit', 'page-height', 'page-width']), Schema.TemplateLiteral([Schema.Finite])]);
const FindKind = Schema.Literals(['', 'again', 'highlightallchange', 'casesensitivitychange', 'entirewordchange', 'diacriticmatchingchange']);
const ViewerSnapshot = Schema.Struct({
    pagesRotation: Schema.Enum(ROTATIONS),
    scrollMode: Schema.Enum(ScrollMode),
    spreadMode: Schema.Enum(SpreadMode),
    currentPageNumber: Schema.Int,
    currentScaleValue: ScaleValue,
});
const FoundEvent = Schema.Struct({
    matchesCount: Schema.Struct({ current: Schema.Int, total: Schema.Int }),
    findState: Schema.optionalKey(Schema.Enum(FindState)),
}).pipe(Schema.encodeKeys({ findState: 'state' }));
const RenderedEvent = Schema.Struct({ pageNumber: Schema.Int, error: Schema.Unknown });

const ViewerAction = Schema.TaggedUnion({
    ZoomIn: {},
    ZoomOut: {},
    SetScale: { value: ScaleValue },
    PreviousPage: {},
    NextPage: {},
    GoToPage: { page: Schema.Int },
    Rotate: { quarterTurns: Schema.Int },
    Find: { query: Schema.String, kind: FindKind, findPrevious: Schema.optional(Schema.Boolean) },
    CloseFind: {},
});

const MountArgs = Schema.Struct({
    url: Schema.String,
    initialPage: Schema.optional(Schema.Int),
    initialScale: Schema.optional(ScaleValue),
    textLayerMode: Schema.optional(Schema.Enum(TEXT_LAYER_MODE)),
    pan: Schema.Boolean,
    pinchDrawingDelayMs: Schema.optional(Schema.Finite),
    actionSeq: Schema.Int,
    action: Schema.NullOr(ViewerAction),
});

const ViewerUpdate = Schema.TaggedUnion({
    Ready: {
        pagesCount: Schema.Int,
        pageLabels: Schema.Array(Schema.String),
        snapshot: ViewerSnapshot,
    },
    ViewChanged: { snapshot: ViewerSnapshot },
    FindUpdated: { matchesCount: Schema.Struct({ current: Schema.Int, total: Schema.Int }) },
    PageRendered: { pageNumber: Schema.Int, failed: Schema.Boolean },
    Failed: { message: Schema.String },
});

const PdfViewerProps = Schema.Struct({
    url: Schema.String,
    href: Schema.String,
    initialPage: Schema.optional(Schema.Int),
    initialScale: Schema.optional(ScaleValue),
    textLayerMode: Schema.optional(Schema.Enum(TEXT_LAYER_MODE)),
    pinchDrawingDelayMs: Schema.optional(Schema.Finite),
    className: Schema.optional(Schema.String),
    controlsClass: Schema.optional(Schema.String),
    stageClass: Schema.optional(Schema.String),
});

const PdfViewerModel = Schema.Struct({
    status: Schema.Literals(['loading', 'ready', 'failed']),
    errorMessage: Schema.NullOr(Schema.String),
    pagesCount: Schema.Int,
    pageLabels: Schema.Array(Schema.String),
    currentPageNumber: Schema.Int,
    currentScaleValue: ScaleValue,
    pagesRotation: Schema.Enum(ROTATIONS),
    scrollMode: Schema.Enum(ScrollMode),
    spreadMode: Schema.Enum(SpreadMode),
    pan: Schema.Boolean,
    findOpen: Schema.Boolean,
    query: Schema.String,
    matchesCount: Schema.Struct({ current: Schema.Int, total: Schema.Int }),
    failedPages: Schema.Array(Schema.Int),
    actionSeq: Schema.Int,
    action: Schema.NullOr(ViewerAction),
});

const PdfViewerMessage = UiSchema.TaggedEnum({
    ReceivedUpdate: { update: ViewerUpdate },
    IssuedAction: { action: ViewerAction },
    ToggledPan: { pan: Schema.Boolean },
    ToggledFind: { open: Schema.Boolean },
    UpdatedQuery: { query: Schema.String },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const applyAction = (pdfViewer: PDFViewer, action: typeof ViewerAction.Type): void => {
    ViewerAction.match(action, {
        ZoomIn: () => {
            pdfViewer.increaseScale();
        },
        ZoomOut: () => {
            pdfViewer.decreaseScale();
        },
        SetScale: ({ value }) => {
            Object.assign(pdfViewer, { currentScaleValue: value });
        },
        PreviousPage: () => {
            pdfViewer.previousPage();
        },
        NextPage: () => {
            pdfViewer.nextPage();
        },
        GoToPage: ({ page }) => {
            Object.assign(pdfViewer, { currentPageNumber: page });
        },
        Rotate: ({ quarterTurns }) => {
            Object.assign(pdfViewer, { pagesRotation: pdfViewer.pagesRotation + quarterTurns * ROTATIONS.CLOCKWISE });
        },
        Find: ({ query, kind, findPrevious }) => {
            pdfViewer.eventBus.dispatch('find', {
                source: pdfViewer,
                query,
                type: kind,
                highlightAll: true,
                ...(findPrevious === undefined ? {} : { findPrevious }),
            });
        },
        CloseFind: () => {
            pdfViewer.eventBus.dispatch('findbarclose', { source: pdfViewer });
        },
    });
};

const attachPdfViewer = (container: HTMLDivElement, initialArgs: typeof MountArgs.Type, changes: Stream.Stream<typeof MountArgs.Type>) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const updates = yield* Effect.acquireRelease(Queue.make<typeof ViewerUpdate.Type, Cause.Done>(), Queue.shutdown);
            const documentResult = yield* PdfDocument.open({ url: initialArgs.url }, initialArgs.url).pipe(Effect.result);
            if (Result.isFailure(documentResult)) {
                return Stream.succeed<typeof ViewerUpdate.Type>({ _tag: 'Failed', message: documentResult.failure.message });
            }
            const document = documentResult.success;
            const rawLabels = yield* Effect.tryPromise({ try: () => document.getPageLabels(), catch: MediaError.of('Unreadable', 'PDF page labels') }).pipe(Effect.orElseSucceed(() => null));
            const pageLabels = Array.makeBy(document.numPages, (index) => {
                const candidate = rawLabels?.[index];
                return candidate !== undefined && String.isNonEmpty(candidate) ? candidate : `${index + 1}`;
            });
            const eventBus = new EventBus();
            const linkService = new PDFLinkService({ eventBus });
            const signal = yield* Effect.abortSignal;
            const viewerOptions: ConstructorParameters<typeof PDFViewer>[0] & { readonly abortSignal: AbortSignal } = {
                container,
                eventBus,
                linkService,
                findController: new PDFFindController({ eventBus, linkService }),
                ...(initialArgs.textLayerMode === undefined ? {} : { textLayerMode: initialArgs.textLayerMode }),
                abortSignal: signal,
            };
            const pdfViewer = yield* Effect.acquireRelease(
                Effect.sync(() => new PDFViewer(viewerOptions)),
                (mounted) =>
                    Effect.sync(() => {
                        mounted.setDocument(null);
                    }),
            );
            const resizeObserver = yield* Effect.acquireRelease(
                Effect.sync(
                    () =>
                        new ResizeObserver(() => {
                            Object.assign(pdfViewer, { currentScaleValue: pdfViewer.currentScaleValue }).update();
                        }),
                ),
                (observer) => Effect.sync(() => observer.disconnect()),
            );
            const runtime = {
                pan: initialArgs.pan,
                pinchDelay: initialArgs.pinchDrawingDelayMs,
                lastActionSeq: initialArgs.actionSeq,
            };
            yield* Effect.acquireRelease(
                Effect.sync(
                    () =>
                        new DragGesture(
                            container,
                            ({ delta: [x, y] }) => {
                                if (runtime.pan) {
                                    pdfViewer.panBy(x, y);
                                }
                            },
                            { pointer: { touch: true } },
                        ),
                ),
                (gesture) => Effect.sync(() => gesture.destroy()),
            );
            yield* Effect.acquireRelease(
                Effect.sync(
                    () =>
                        new PinchGesture(
                            container,
                            ({ offset: [target], origin }) => {
                                if (runtime.pinchDelay !== undefined) {
                                    pdfViewer.updateScale({ scaleFactor: target / pdfViewer.currentScale, origin: [...origin], drawingDelay: runtime.pinchDelay });
                                }
                            },
                            {
                                from: () => [pdfViewer.currentScale, 0],
                                scaleBounds: SCALE_BOUNDS,
                                pointer: { touch: true },
                                preventDefault: true,
                                eventOptions: { passive: false },
                            },
                        ),
                ),
                (gesture) => Effect.sync(() => gesture.destroy()),
            );
            const publishSnapshot = (ready: boolean) => {
                const decoded = Schema.decodeUnknownOption(ViewerSnapshot)(pdfViewer);
                if (Option.isSome(decoded)) {
                    Queue.offerUnsafe(updates, ready ? { _tag: 'Ready', pagesCount: pdfViewer.pagesCount, pageLabels, snapshot: decoded.value } : { _tag: 'ViewChanged', snapshot: decoded.value });
                }
            };
            eventBus.on(
                'pagesinit',
                () => {
                    const initResult = Result.try({
                        try: () => {
                            pdfViewer.setPageLabels(rawLabels);
                            Object.assign(pdfViewer, {
                                currentScaleValue: initialArgs.initialScale ?? DEFAULT_SCALE,
                                ...(initialArgs.initialPage === undefined ? {} : { currentPageNumber: initialArgs.initialPage }),
                            });
                            resizeObserver.observe(container);
                        },
                        catch: MediaError.of('Unsupported', 'PDF viewer view'),
                    });
                    if (Result.isSuccess(initResult)) {
                        publishSnapshot(true);
                    } else {
                        Queue.offerUnsafe(updates, { _tag: 'Failed', message: initResult.failure.message });
                    }
                },
                { signal },
            );
            ['pagechanging', 'scalechanging', 'rotationchanging', 'scrollmodechanged', 'spreadmodechanged'].forEach((name) => eventBus.on(name, () => publishSnapshot(false), { signal }));
            ['updatefindmatchescount', 'updatefindcontrolstate'].forEach((name) =>
                eventBus.on(
                    name,
                    (event: unknown) => {
                        const decoded = Schema.decodeUnknownOption(FoundEvent)(event);
                        if (Option.isSome(decoded)) {
                            Queue.offerUnsafe(updates, { _tag: 'FindUpdated', matchesCount: decoded.value.matchesCount });
                        }
                    },
                    { signal },
                ),
            );
            eventBus.on(
                'pagerendered',
                (event: unknown) => {
                    const decoded = Schema.decodeUnknownOption(RenderedEvent)(event);
                    if (Option.isSome(decoded)) {
                        Queue.offerUnsafe(updates, { _tag: 'PageRendered', pageNumber: decoded.value.pageNumber, failed: !Predicate.isNullish(decoded.value.error) });
                    }
                },
                { signal },
            );
            linkService.setViewer(pdfViewer);
            linkService.setDocument(document);
            pdfViewer.setDocument(document);
            yield* changes.pipe(
                Stream.runForEach((next) =>
                    Effect.sync(() => {
                        runtime.pan = next.pan;
                        runtime.pinchDelay = next.pinchDrawingDelayMs;
                        if (next.actionSeq > runtime.lastActionSeq && next.action !== null) {
                            runtime.lastActionSeq = next.actionSeq;
                            applyAction(pdfViewer, next.action);
                        }
                    }),
                ),
                Effect.forkScoped,
            );
            return Stream.fromQueue(updates);
        }),
    );

const MountPdfViewer = Mount.makeStream('PdfViewer', { args: MountArgs }, attachPdfViewer);

const pageLabel = (labels: readonly string[], pageNumber: number): string => labels[pageNumber - 1] ?? `${pageNumber}`;

const formatMatchStatus = (query: string, matchesCount: { readonly current: number; readonly total: number }): string =>
    Match.value({ query, ...matchesCount }).pipe(
        Match.when({ query: '' }, () => 'Search text'),
        Match.when({ total: 0 }, () => 'No matches'),
        Match.orElse(({ current, total }) => `${current} of ${total}`),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const PdfViewerComponent = Html.component({
    name: 'PdfViewer',
    props: PdfViewerProps,
    model: PdfViewerModel,
    message: PdfViewerMessage,
}).make({
    init: ($) => ({
        status: 'loading' as const,
        errorMessage: null,
        pagesCount: 0,
        pageLabels: [],
        currentPageNumber: $.props.initialPage ?? 1,
        currentScaleValue: $.props.initialScale ?? DEFAULT_SCALE,
        pagesRotation: ROTATIONS.UPRIGHT,
        scrollMode: ScrollMode.VERTICAL,
        spreadMode: SpreadMode.NONE,
        pan: false,
        findOpen: false,
        query: '',
        matchesCount: { current: 0, total: 0 },
        failedPages: [],
        actionSeq: 0,
        action: null,
    }),
    update: {
        ReceivedUpdate: ($, { update }) =>
            ViewerUpdate.match(update, {
                Ready: ({ pagesCount, pageLabels, snapshot }) => $.evolve({ status: 'ready' as const, errorMessage: null, pagesCount, pageLabels, ...snapshot }),
                ViewChanged: ({ snapshot }) => $.evolve(snapshot),
                FindUpdated: ({ matchesCount }) => $.evolve({ matchesCount }),
                PageRendered: ({ pageNumber, failed }) =>
                    $.evolve({
                        failedPages: failed ? Array.dedupe([...$.model.failedPages, pageNumber]) : $.model.failedPages.filter((page) => page !== pageNumber),
                    }),
                Failed: ({ message }) => $.evolve({ status: 'failed' as const, errorMessage: message }),
            }),
        IssuedAction: ($, { action }) => $.evolve({ actionSeq: $.model.actionSeq + 1, action }),
        ToggledPan: ($, { pan }) => $.evolve({ pan }),
        ToggledFind: ($, { open }) =>
            $.evolve({
                findOpen: open,
                actionSeq: $.model.actionSeq + 1,
                action: open ? { _tag: 'Find' as const, query: $.model.query, kind: 'highlightallchange' as const } : { _tag: 'CloseFind' as const },
            }),
        UpdatedQuery: ($, { query }) =>
            $.evolve({
                query,
                actionSeq: $.model.actionSeq + 1,
                action: { _tag: 'Find' as const, query, kind: '' as const },
            }),
    },
    view: (h, model) => {
        const { props } = h;
        const zoomItems = [{ value: 'zoom-out' }, { value: 'page-fit' }, { value: 'page-width' }, { value: 'zoom-in' }];
        const viewOptionItems = [{ value: 'pan' }, { value: 'rotate' }];
        return h.div.class(props.className).children(
            model.status === 'ready'
                ? h.div.class(props.controlsClass).children(
                      Toolbar(h, {
                          key: 'zoom-toolbar',
                          props: { items: zoomItems },
                          view: (toolbar) =>
                              toolbar
                                  .root(h.div)
                                  .attr('aria-label', 'Zoom')
                                  .children(
                                      Button(h, {
                                          element: toolbar.button({ element: h.button.key('zoom-out'), value: 'zoom-out' }),
                                          onPress: PdfViewerMessage.IssuedAction({ action: { _tag: 'ZoomOut' } }),
                                      })
                                          .attr('aria-label', 'Zoom out')
                                          .children(Lucide(h, Minus, { size: 16 })),
                                      ...Record.collect(FIT_SCALES, (scale, label) =>
                                          Toggle(h, {
                                              element: toolbar.button({ element: h.button.key(scale), value: scale }),
                                              props: { pressed: model.currentScaleValue === scale },
                                              onToggle: () => PdfViewerMessage.IssuedAction({ action: { _tag: 'SetScale', value: scale } }),
                                          }).children(label),
                                      ),
                                      Button(h, {
                                          element: toolbar.button({ element: h.button.key('zoom-in'), value: 'zoom-in' }),
                                          onPress: PdfViewerMessage.IssuedAction({ action: { _tag: 'ZoomIn' } }),
                                      })
                                          .attr('aria-label', 'Zoom in')
                                          .children(Lucide(h, Plus, { size: 16 })),
                                  ),
                      }),
                      h.a.attrs({ href: `${props.href}#page=${model.currentPageNumber}`, rel: 'noreferrer', target: '_blank' }).children('Original', Lucide(h, ArrowUpRight, { size: 16 })),
                      h.div.attrs({ role: 'group', 'aria-label': 'Pages' }).children(
                          Button(h, {
                              props: { disabled: model.currentPageNumber <= 1 },
                              onPress: PdfViewerMessage.IssuedAction({ action: { _tag: 'PreviousPage' } }),
                          })
                              .attr('aria-label', 'Previous page')
                              .children(Lucide(h, ChevronLeft, { size: 16 })),
                          h.select
                              .attr('aria-label', 'Page')
                              .value(`${model.currentPageNumber}`)
                              .on('change', ({ value }) => PdfViewerMessage.IssuedAction({ action: { _tag: 'GoToPage', page: Number(value) } }))
                              .children(
                                  Array.makeBy(model.pagesCount, (index) => {
                                      const page = index + 1;
                                      return h.option.key(`${page}`).attr('value', `${page}`).children(pageLabel(model.pageLabels, page));
                                  }),
                              ),
                          Button(h, {
                              props: { disabled: model.currentPageNumber >= model.pagesCount },
                              onPress: PdfViewerMessage.IssuedAction({ action: { _tag: 'NextPage' } }),
                          })
                              .attr('aria-label', 'Next page')
                              .children(Lucide(h, ChevronRight, { size: 16 })),
                      ),
                      h.details(
                          h.summary('Tools'),
                          Toolbar(h, {
                              key: 'view-options-toolbar',
                              props: { items: viewOptionItems },
                              view: (toolbar) =>
                                  toolbar
                                      .root(h.div)
                                      .attr('aria-label', 'View options')
                                      .children(
                                          Toggle(h, {
                                              element: toolbar.button({ element: h.button.key('pan'), value: 'pan' }),
                                              props: { pressed: model.pan },
                                              onToggle: ({ pressed }) => PdfViewerMessage.ToggledPan({ pan: pressed }),
                                          }).children('Pan'),
                                          Button(h, {
                                              element: toolbar.button({ element: h.button.key('rotate'), value: 'rotate' }),
                                              onPress: PdfViewerMessage.IssuedAction({ action: { _tag: 'Rotate', quarterTurns: 1 } }),
                                          }).children(Lucide(h, RotateCw, { size: 16 }), 'Rotate view'),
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
                                              Input(h, {
                                                  element: field.control(h.input),
                                                  props: { value: model.query },
                                                  onUpdate: ({ value }) => PdfViewerMessage.UpdatedQuery({ query: value }),
                                              })
                                                  .attr('type', 'search')
                                                  .on('keydown', ({ key, shift }) => (key === 'Enter' ? PdfViewerMessage.IssuedAction({ action: { _tag: 'Find', query: model.query, kind: 'again', findPrevious: shift } }) : undefined), { preventDefault: true }),
                                          ),
                                  }),
                                  Button(h, {
                                      props: { disabled: model.query === '' },
                                      onPress: PdfViewerMessage.UpdatedQuery({ query: '' }),
                                  }).children('Clear'),
                                  Button(h, {
                                      props: { disabled: model.matchesCount.total === 0 },
                                      onPress: PdfViewerMessage.IssuedAction({ action: { _tag: 'Find', query: model.query, kind: 'again', findPrevious: true } }),
                                  })
                                      .attr('aria-label', 'Previous match')
                                      .children(Lucide(h, ChevronLeft, { size: 16 })),
                                  Button(h, {
                                      props: { disabled: model.matchesCount.total === 0 },
                                      onPress: PdfViewerMessage.IssuedAction({ action: { _tag: 'Find', query: model.query, kind: 'again' } }),
                                  })
                                      .attr('aria-label', 'Next match')
                                      .children(Lucide(h, ChevronRight, { size: 16 })),
                                  h.output(formatMatchStatus(model.query, model.matchesCount)),
                              ),
                          ),
                  )
                : undefined,
            model.status === 'failed' && model.errorMessage !== null ? h.p.attr('role', 'alert').children(model.errorMessage) : undefined,
            h.div
                .class(props.stageClass)
                .attr('data-pan', model.pan ? '' : undefined)
                .on('dblclick', () => (model.pan ? PdfViewerMessage.IssuedAction({ action: { _tag: 'ZoomIn' } }) : undefined))
                .onMount(
                    MountPdfViewer({
                        url: props.url,
                        initialPage: props.initialPage,
                        initialScale: props.initialScale,
                        textLayerMode: props.textLayerMode,
                        pan: model.pan,
                        pinchDrawingDelayMs: props.pinchDrawingDelayMs,
                        actionSeq: model.actionSeq,
                        action: model.action,
                    }).pipe(Mount.map((update) => PdfViewerMessage.ReceivedUpdate({ update }))),
                )
                .children(h.div.class('pdfViewer')),
        );
    },
});

const PdfViewer = Object.assign(PdfViewerComponent, {
    TextLayerMode: TEXT_LAYER_MODE,
    Props: PdfViewerProps,
    Action: ViewerAction,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfViewer };
