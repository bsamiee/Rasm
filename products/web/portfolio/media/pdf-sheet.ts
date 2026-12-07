import { PdfDocument } from '@rasm/media/pdf-document';
import { PdfViewer } from '@rasm/media/pdf-viewer';
import { type Cause, Effect, Match, Option, Predicate, Queue, Result, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { AnnotationEditorType, AnnotationMode } from 'pdfjs-dist';
import { EventBus, PDFLinkService, PDFViewer, ScrollMode, SpreadMode } from 'pdfjs-dist/web/pdf_viewer.mjs';
import '#/media/pdf-sheet.css';
import { MediaStatus } from '#/media/status';
import { assetUrl } from '#/model/api';
import { PdfAsset, Sheet } from '#/model/asset';

// --- [MODELS] --------------------------------------------------------------------------

const previewMountArgs = {
    url: Schema.String,
    page: Schema.Int,
    attempt: Schema.Int,
};

const PreviewEvent = Schema.TaggedUnion({
    Ready: {},
    PageFailed: {},
    LoadFailed: { reason: Schema.Literals(['Protected', 'Missing', 'Unreadable', 'Unsupported', 'Unavailable']) },
});

const PageRenderedEvent = Schema.Struct({
    pageNumber: Schema.Int,
    error: Schema.Unknown,
});

const PdfSheetProps = Schema.Struct({
    asset: PdfAsset,
    page: Sheet,
    expanded: Schema.Boolean,
});

class PdfSheetModel extends Schema.Opaque<PdfSheetModel>()(
    Schema.Struct({
        status: Schema.Literals(['loading', 'ready', 'failed']),
        reason: Schema.NullOr(Schema.Literals(['Protected', 'Missing', 'Unreadable', 'Unsupported', 'Unavailable', 'Render'])),
        attempt: Schema.Int,
    }),
) {}

const PdfSheetMessage = UiSchema.TaggedEnum({
    ReceivedPreview: { event: PreviewEvent },
    ClickedRetry: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const detachViewer = (mounted: PDFViewer) =>
    Effect.sync(() => {
        mounted.setDocument(null);
    });

const disconnectResize = (observer: ResizeObserver) =>
    Effect.sync(() => {
        observer.disconnect();
    });

const MountSheetPreview = Mount.makeStream('SheetPreview', { args: previewMountArgs }, (container: HTMLDivElement, initialArgs) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const updates = yield* Effect.acquireRelease(Queue.make<typeof PreviewEvent.Type, Cause.Done>(), Queue.shutdown);
            const documentResult = yield* PdfDocument.open({ url: initialArgs.url, disableStream: true, disableAutoFetch: true }, initialArgs.url).pipe(Effect.result);
            if (Result.isFailure(documentResult)) {
                return Stream.succeed<typeof PreviewEvent.Type>({ _tag: 'LoadFailed', reason: documentResult.failure.reason._tag });
            }
            const document = documentResult.success;
            const eventBus = new EventBus();
            const linkService = new PDFLinkService({ eventBus });
            const signal = yield* Effect.abortSignal;
            const viewerOptions: ConstructorParameters<typeof PDFViewer>[0] & { readonly abortSignal: AbortSignal } = {
                container,
                eventBus,
                linkService,
                removePageBorders: true,
                annotationEditorMode: AnnotationEditorType.DISABLE,
                annotationMode: AnnotationMode.ENABLE,
                textLayerMode: PdfViewer.TextLayerMode.DISABLE,
                abortSignal: signal,
            };
            const pdfViewer = yield* Effect.acquireRelease(
                Effect.sync(() => new PDFViewer(viewerOptions)),
                detachViewer,
            );
            const resizeObserver = yield* Effect.acquireRelease(
                Effect.sync(
                    () =>
                        new ResizeObserver(() => {
                            Object.assign(pdfViewer, { currentScaleValue: 'page-fit' }).update();
                        }),
                ),
                disconnectResize,
            );
            eventBus.on(
                'pagesinit',
                () => {
                    Object.assign(pdfViewer, {
                        currentScaleValue: 'page-fit',
                        scrollMode: ScrollMode.PAGE,
                        spreadMode: SpreadMode.NONE,
                        currentPageNumber: initialArgs.page,
                    });
                    resizeObserver.observe(container);
                    Queue.offerUnsafe(updates, { _tag: 'Ready' });
                },
                { signal },
            );
            eventBus.on(
                'pagerendered',
                (event: unknown) => {
                    const decoded = Schema.decodeUnknownOption(PageRenderedEvent)(event);
                    if (Option.isSome(decoded) && decoded.value.pageNumber === initialArgs.page && !Predicate.isNullish(decoded.value.error)) {
                        Queue.offerUnsafe(updates, { _tag: 'PageFailed' });
                    }
                },
                { signal },
            );
            linkService.setViewer(pdfViewer);
            linkService.setDocument(document);
            pdfViewer.setDocument(document);
            return Stream.fromQueue(updates);
        }),
    ),
);

const failureMessage = (reason: Exclude<PdfSheetModel['reason'], null>): string =>
    Match.value(reason).pipe(
        Match.when('Protected', () => 'PDF is password protected'),
        Match.when('Missing', () => 'PDF not found'),
        Match.when('Unreadable', () => 'Browser cannot read PDF'),
        Match.when('Unsupported', () => 'Browser cannot read PDF'),
        Match.when('Render', () => 'Sheet failed to render'),
        Match.when('Unavailable', () => 'PDF failed to load'),
        Match.exhaustive,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const PdfSheet = Html.component({
    name: 'PdfSheet',
    props: PdfSheetProps,
    model: PdfSheetModel,
    message: PdfSheetMessage,
}).make({
    init: () => ({ status: 'loading' as const, reason: null, attempt: 0 }),
    update: {
        ReceivedPreview: ($, { event }) =>
            PreviewEvent.match(event, {
                Ready: () => $.evolve({ status: 'ready' as const, reason: null }),
                PageFailed: () => $.evolve({ status: 'failed' as const, reason: 'Render' as const }),
                LoadFailed: ({ reason }) => $.evolve({ status: 'failed' as const, reason }),
            }),
        ClickedRetry: ($) => $.evolve({ status: 'loading' as const, reason: null, attempt: $.model.attempt + 1 }),
    },
    view: (h, model) => {
        const { asset, page, expanded } = h.props;
        const url = assetUrl(asset.id);
        if (expanded) {
            return PdfViewer(h, {
                key: `pdf-viewer-${asset.id}-${page.number}`,
                props: {
                    url,
                    href: url,
                    initialPage: page.number,
                    initialScale: 'page-fit',
                    pinchDrawingDelayMs: 400,
                    className: 'pdf-sheet',
                    controlsClass: 'viewer-controls',
                    stageClass: 'viewer-stage sheet-scroller',
                },
            });
        }
        return h.div.class('sheet-preview-host').children(
            model.status === 'loading' ? MediaStatus.loading(h) : undefined,
            model.status === 'failed' && model.reason !== null
                ? MediaStatus.failure(h, {
                      asset,
                      message: failureMessage(model.reason),
                      onRetry: model.reason === 'Unavailable' ? PdfSheetMessage.ClickedRetry() : undefined,
                  })
                : undefined,
            h.div
                .key(`preview-${asset.id}-${page.number}-${model.attempt}`)
                .class('sheet-preview')
                .attr('inert', '')
                .onMount(MountSheetPreview({ url, page: page.number, attempt: model.attempt }).pipe(Mount.map((event) => PdfSheetMessage.ReceivedPreview({ event }))))
                .children(h.div.class('pdfViewer')),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfSheet };
