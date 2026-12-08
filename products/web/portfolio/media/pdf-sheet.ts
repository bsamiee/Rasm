import { PdfError } from '@rasm/pdf/errors';
import { Reader } from '@rasm/pdf/viewer/reader';
import { Icon } from '@rasm/web-ui/display/icon';
import { Duration, Match, Predicate, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { ArrowUpRight } from 'lucide';
import '#/media/pdf-sheet.css';
import { MediaStatus } from '#/media/status';
import { Asset } from '#/model/asset';

// --- [MODELS] --------------------------------------------------------------------------

const SheetState = Schema.TaggedUnion({
    Loading: {},
    Ready: {},
    Failed: { reason: Schema.Union([PdfError.fields.reason, Schema.TaggedStruct('Render', {})]) },
});

const PdfSheetProps = Schema.Struct({ asset: Asset.cases.pdf, page: Asset.Sheet, expanded: Schema.Boolean });

const PdfSheetModel = Schema.Struct({ state: SheetState, attempt: Schema.Int, page: Schema.Int });

const PdfSheetMessage = UiSchema.TaggedEnum({ Received: { event: Reader.Emitted }, ClickedRetry: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const copy = Match.type<(typeof SheetState.cases.Failed.Type)['reason']>().pipe(
    Match.tags({
        Missing: () => 'PDF not found',
        Unavailable: () => 'PDF failed to load',
        PasswordRequired: () => 'PDF is password protected',
        PasswordRejected: () => 'PDF is password protected',
        Render: () => 'Sheet failed to render',
    }),
    Match.orElse(() => 'Browser cannot read PDF'),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const PdfSheet = Html.component({
    name: 'PdfSheet',
    props: PdfSheetProps,
    model: PdfSheetModel,
    message: PdfSheetMessage,
}).make({
    init: ($) => ({ state: SheetState.cases.Loading.make({}), attempt: 0, page: $.props.page.number }),
    update: {
        Received: ($, { event }) =>
            Match.value(event).pipe(
                Match.tags({
                    Ready: () => $.evolve({ state: SheetState.cases.Ready.make({}) }),
                    ViewChanged: ({ snapshot }) => $.evolve({ page: snapshot.currentPageNumber }),
                    PageRendered: ({ pageNumber, failed }) => (failed && pageNumber === $.props.page.number ? $.evolve({ state: SheetState.cases.Failed.make({ reason: { _tag: 'Render' } }) }) : $.model),
                    Failed: ({ reason }) => $.evolve({ state: SheetState.cases.Failed.make({ reason }) }),
                }),
                Match.orElse(() => $.model),
            ),
        ClickedRetry: ($) => $.evolve({ state: SheetState.cases.Loading.make({}), attempt: $.model.attempt + 1 }),
    },
    view: (h, model) => {
        const { asset, page, expanded } = h.props;
        const reader = Reader(h, {
            key: `reader-${model.attempt}`,
            props: { source: { url: asset.href }, page: page.number, mode: expanded ? Reader.Mode.cases.Full.make({ gestures: { wheel: 0.01, drawingDelay: Duration.millis(400) } }) : Reader.Mode.cases.Preview.make({}) },
            onEmit: (event) => PdfSheetMessage.Received({ event }),
            slots: {
                actions: expanded
                    ? h.a
                          .class('sheet-original')
                          .attrs({ href: `${asset.href}#page=${model.page}`, rel: 'noreferrer', target: '_blank' })
                          .children('Original', Icon(h, { key: 'original', props: { icon: ArrowUpRight } }))
                    : undefined,
            },
        });
        return expanded
            ? h.div.class('pdf-sheet').children(
                  SheetState.matchOrElse(model.state, { Failed: ({ reason }) => h.p.attr('role', 'alert').children(copy(reason)) }, () => undefined),
                  reader,
              )
            : h.div.class('sheet-preview-host').children(
                  SheetState.match(model.state, {
                      Loading: () => MediaStatus.loading(h),
                      Ready: () => undefined,
                      Failed: ({ reason }) => MediaStatus.failure(h, { asset, message: copy(reason), onRetry: Predicate.isTagged(reason, 'Unavailable') ? PdfSheetMessage.ClickedRetry() : undefined }),
                  }),
                  reader,
              );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfSheet };
