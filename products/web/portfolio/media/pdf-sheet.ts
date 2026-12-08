import { PdfError } from '@rasm/pdf/errors';
import { Pdf } from '@rasm/pdf/pdfjs/viewer';
import { Icon } from '@rasm/web-ui/icon';
import { Effect, Match, Record, Result, Schema, Stream, String } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Field, Input, Toggle, Toolbar } from 'effect/ui/kit';
import { ArrowUpRight, ChevronLeft, ChevronRight, type IconNode, Minus, Plus, RotateCw } from 'lucide';
import { AnnotationEditorType, AnnotationMode } from 'pdfjs-dist';
import { ScrollMode, SpreadMode } from 'pdfjs-dist/web/pdf_viewer.mjs';
import '#/media/pdf-sheet.css';
import { MediaStatus } from '#/media/status';
import { assetUrl } from '#/model/api';
import { PdfAsset, Sheet } from '#/model/asset';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIT_SCALES = { 'page-fit': 'Fit page', 'page-width': 'Fit width' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const ViewerEvent = Schema.TaggedUnion({
    Ready: { pageLabels: Schema.Array(Schema.String), snapshot: Pdf.Snapshot },
    ViewChanged: { snapshot: Pdf.Snapshot },
    FindUpdated: { matchesCount: Pdf.MatchesCount },
    PageFailed: {},
    Failed: { reason: PdfError.fields.reason, message: Schema.String },
});

const PdfSheetProps = Schema.Struct({ asset: PdfAsset, page: Sheet, expanded: Schema.Boolean });

class PdfSheetModel extends Schema.Opaque<PdfSheetModel>()(
    Schema.Struct({
        status: Schema.Literals(['loading', 'ready', 'failed']),
        reason: Schema.NullOr(Schema.Union([PdfError.fields.reason, Schema.TaggedStruct('Render', {})])),
        errorMessage: Schema.String,
        attempt: Schema.Int,
        pageLabels: Schema.Array(Schema.String),
        currentPageNumber: Schema.Int,
        currentScaleValue: Pdf.ScaleValue,
        pan: Schema.Boolean,
        findOpen: Schema.Boolean,
        query: Schema.String,
        matchesCount: Pdf.MatchesCount,
        actionSeq: Schema.Int,
        action: Schema.NullOr(Pdf.Action),
    }),
) {}

const PdfSheetMessage = UiSchema.TaggedEnum({
    ReceivedEvent: { event: ViewerEvent },
    ClickedRetry: {},
    IssuedAction: { action: Pdf.Action },
    ToggledPan: { pan: Schema.Boolean },
    ToggledFind: { open: Schema.Boolean },
    UpdatedQuery: { query: Schema.String },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const MountPdf = Mount.makeStream('PdfSheet', { args: { url: Schema.String, page: Schema.Int, expanded: Schema.Boolean, attempt: Schema.Int, actionSeq: Schema.Int, action: Schema.NullOr(Pdf.Action) } }, (container: HTMLDivElement, initialArgs, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const handle = yield* Pdf.mount(container, {
                url: initialArgs.url,
                initialPage: initialArgs.page,
                initialScale: 'page-fit',
                ...(initialArgs.expanded
                    ? { pinchDrawingDelayMs: 400 }
                    : {
                          disableStream: true,
                          disableAutoFetch: true,
                          removePageBorders: true,
                          annotationEditorMode: AnnotationEditorType.DISABLE,
                          annotationMode: AnnotationMode.ENABLE,
                          textLayerMode: Pdf.TextLayerMode.DISABLE,
                          scrollMode: ScrollMode.PAGE,
                          spreadMode: SpreadMode.NONE,
                          gestures: false,
                      }),
            });
            yield* changes.pipe(
                Stream.mapAccum(
                    () => initialArgs.actionSeq,
                    (seen, next) => (next.actionSeq > seen && next.action !== null ? [next.actionSeq, [next.action]] : [seen, []]),
                ),
                Stream.runForEach(handle.dispatch),
                Effect.forkScoped,
            );
            return handle.events.pipe(
                Stream.filterMap((event) =>
                    Pdf.Event.match(event, {
                        Ready: ({ pageLabels, snapshot }) => Result.succeed<typeof ViewerEvent.Type>({ _tag: 'Ready', pageLabels: [...pageLabels], snapshot }),
                        ViewChanged: ({ snapshot }) => Result.succeed<typeof ViewerEvent.Type>({ _tag: 'ViewChanged', snapshot }),
                        FindUpdated: ({ matchesCount }) => Result.succeed<typeof ViewerEvent.Type>({ _tag: 'FindUpdated', matchesCount }),
                        PageRendered: ({ pageNumber, failed }) => (failed && pageNumber === initialArgs.page ? Result.succeed<typeof ViewerEvent.Type>({ _tag: 'PageFailed' }) : Result.failVoid),
                        Failed: ({ reason, message }) => Result.succeed<typeof ViewerEvent.Type>({ _tag: 'Failed', reason, message }),
                    }),
                ),
            );
        }).pipe(Effect.catchTag('PdfError', ({ reason, message }) => Effect.succeed(Stream.succeed<typeof ViewerEvent.Type>({ _tag: 'Failed', reason, message })))),
    ),
);

const issue = (action: typeof Pdf.Action.Type) => PdfSheetMessage.IssuedAction({ action });

// --- [COMPOSITION] ---------------------------------------------------------------------

const PdfSheet = Html.component({
    name: 'PdfSheet',
    props: PdfSheetProps,
    model: PdfSheetModel,
    message: PdfSheetMessage,
}).make({
    init: ($) => ({ status: 'loading' as const, reason: null, errorMessage: '', attempt: 0, pageLabels: [], currentPageNumber: $.props.page.number, currentScaleValue: 'page-fit' as const, pan: false, findOpen: false, query: '', matchesCount: { current: 0, total: 0 }, actionSeq: 0, action: null }),
    update: {
        ReceivedEvent: ($, { event }) =>
            ViewerEvent.match(event, {
                Ready: ({ pageLabels, snapshot }) => $.evolve({ status: 'ready' as const, reason: null, pageLabels, ...snapshot }),
                ViewChanged: ({ snapshot }) => $.evolve(snapshot),
                FindUpdated: ({ matchesCount }) => $.evolve({ matchesCount }),
                PageFailed: () => $.evolve({ status: 'failed' as const, reason: { _tag: 'Render' as const } }),
                Failed: ({ reason, message }) => $.evolve({ status: 'failed' as const, reason, errorMessage: message }),
            }),
        ClickedRetry: ($) => $.evolve({ status: 'loading' as const, reason: null, attempt: $.model.attempt + 1 }),
        IssuedAction: ($, { action }) => $.evolve({ actionSeq: $.model.actionSeq + 1, action }),
        ToggledPan: ($, { pan }) => $.evolve({ pan, actionSeq: $.model.actionSeq + 1, action: { _tag: 'SetPan' as const, pan } }),
        ToggledFind: ($, { open }) => $.evolve({ findOpen: open, actionSeq: $.model.actionSeq + 1, action: open ? { _tag: 'Find' as const, query: $.model.query, kind: 'highlightallchange' as const } : { _tag: 'CloseFind' as const } }),
        UpdatedQuery: ($, { query }) => $.evolve({ query, actionSeq: $.model.actionSeq + 1, action: { _tag: 'Find' as const, query, kind: '' as const } }),
    },
    view: (h, model) => {
        const { asset, page, expanded } = h.props;
        const url = assetUrl(asset.id);
        const mount = MountPdf({ url, page: page.number, expanded, attempt: model.attempt, actionSeq: model.actionSeq, action: model.action }).pipe(Mount.map((event) => PdfSheetMessage.ReceivedEvent({ event })));
        if (!expanded) {
            return h.div.class('sheet-preview-host').children(
                model.status === 'loading' ? MediaStatus.loading(h) : undefined,
                model.status === 'failed' && model.reason !== null
                    ? MediaStatus.failure(h, {
                          asset,
                          message: {
                              Malformed: 'Browser cannot read PDF',
                              Missing: 'PDF not found',
                              Unavailable: 'PDF failed to load',
                              PasswordRequired: 'PDF is password protected',
                              PasswordRejected: 'PDF is password protected',
                              Engine: 'Browser cannot read PDF',
                              Exit: 'Browser cannot read PDF',
                              Render: 'Sheet failed to render',
                          }[model.reason._tag],
                          onRetry: model.reason._tag === 'Unavailable' ? PdfSheetMessage.ClickedRetry() : undefined,
                      })
                    : undefined,
                h.div.key(`preview-${asset.id}-${page.number}-${model.attempt}`).class('sheet-preview').attr('inert', '').onMount(mount).children(h.div.class('pdfViewer')),
            );
        }
        const iconBtn = ({ label, icon, action, disabled = false }: { readonly label: string; readonly icon: IconNode; readonly action: typeof Pdf.Action.Type; readonly disabled?: boolean }) =>
            Button(h, { props: { disabled }, onPress: issue(action) })
                .attr('aria-label', label)
                .children(Icon(h, icon, { size: 16 }));
        const failure = model.status === 'failed' ? h.p.attr('role', 'alert').children(model.errorMessage) : undefined;
        const controls =
            model.status === 'ready'
                ? h.div.class('viewer-controls').children(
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
                                          .children(Icon(h, Minus, { size: 16 })),
                                      ...Record.collect(FIT_SCALES, (scale, label) => Toggle(h, { element: tb.button({ element: h.button.key(scale), value: scale }), props: { pressed: model.currentScaleValue === scale }, onToggle: () => issue({ _tag: 'SetScale', value: scale }) }).children(label)),
                                      Button(h, { element: tb.button({ element: h.button.key('zoom-in'), value: 'zoom-in' }), onPress: issue({ _tag: 'StepScale', delta: 1 }) })
                                          .attr('aria-label', 'Zoom in')
                                          .children(Icon(h, Plus, { size: 16 })),
                                  ),
                      }),
                      h.a.attrs({ href: `${url}#page=${model.currentPageNumber}`, rel: 'noreferrer', target: '_blank' }).children('Original', Icon(h, ArrowUpRight, { size: 16 })),
                      h.div.attrs({ role: 'group', 'aria-label': 'Pages' }).children(
                          iconBtn({ label: 'Previous page', icon: ChevronLeft, action: { _tag: 'StepPage', delta: -1 }, disabled: model.currentPageNumber <= 1 }),
                          h.select
                              .attr('aria-label', 'Page')
                              .value(`${model.currentPageNumber}`)
                              .on('change', ({ value }) => issue({ _tag: 'GoToPage', page: Number(value) }))
                              .children(
                                  model.pageLabels.map((label, index) =>
                                      h.option
                                          .key(`${index + 1}`)
                                          .attr('value', `${index + 1}`)
                                          .children(label),
                                  ),
                              ),
                          iconBtn({ label: 'Next page', icon: ChevronRight, action: { _tag: 'StepPage', delta: 1 }, disabled: model.currentPageNumber >= model.pageLabels.length }),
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
                                          Toggle(h, { element: tb.button({ element: h.button.key('pan'), value: 'pan' }), props: { pressed: model.pan }, onToggle: ({ pressed }) => PdfSheetMessage.ToggledPan({ pan: pressed }) }).children('Pan'),
                                          Button(h, { element: tb.button({ element: h.button.key('rotate'), value: 'rotate' }), onPress: issue({ _tag: 'Rotate' }) }).children(Icon(h, RotateCw, { size: 16 }), 'Rotate view'),
                                      ),
                          }),
                          h.p('Select text to copy. Drag with Pan on or press arrow keys on focused page to move'),
                      ),
                      h.details
                          .open(model.findOpen)
                          .on('toggle', ({ open }) => PdfSheetMessage.ToggledFind({ open }))
                          .children(
                              h.summary('Find'),
                              h.div(
                                  Field(h, {
                                      key: 'pdf-find-field',
                                      props: { filled: String.isNonEmpty(model.query) },
                                      view: (field) =>
                                          field.root(h.div).children(
                                              field.label(h.label).children('Find in document'),
                                              Input(h, { element: field.control(h.input), props: { value: model.query }, onUpdate: ({ value }) => PdfSheetMessage.UpdatedQuery({ query: value }) })
                                                  .attr('type', 'search')
                                                  .on('keydown', ({ key, shift }) => (key === 'Enter' ? issue({ _tag: 'Find', query: model.query, kind: 'again', findPrevious: shift }) : undefined), { preventDefault: true }),
                                          ),
                                  }),
                                  Button(h, { props: { disabled: model.query === '' }, onPress: PdfSheetMessage.UpdatedQuery({ query: '' }) }).children('Clear'),
                                  iconBtn({ label: 'Previous match', icon: ChevronLeft, action: { _tag: 'Find', query: model.query, kind: 'again', findPrevious: true }, disabled: model.matchesCount.total === 0 }),
                                  iconBtn({ label: 'Next match', icon: ChevronRight, action: { _tag: 'Find', query: model.query, kind: 'again' }, disabled: model.matchesCount.total === 0 }),
                                  h.output(
                                      Match.value({ query: model.query, ...model.matchesCount }).pipe(
                                          Match.when({ query: '' }, () => 'Search text'),
                                          Match.when({ total: 0 }, () => 'No matches'),
                                          Match.orElse(({ current, total }) => `${current} of ${total}`),
                                      ),
                                  ),
                              ),
                          ),
                  )
                : undefined;
        return h.div.class('pdf-sheet').children(
            failure,
            controls,
            h.div
                .class('viewer-stage', 'sheet-scroller')
                .attr('data-pan', model.pan ? '' : undefined)
                .on('dblclick', () => (model.pan ? issue({ _tag: 'StepScale', delta: 1 }) : undefined))
                .onMount(mount)
                .children(h.div.class('pdfViewer')),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfSheet };
