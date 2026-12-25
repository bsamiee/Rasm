import { WebMediaError } from '@rasm/web-media/errors';
import { PdfReader } from '@rasm/web-media/view/pdf/reader';
import { Icon } from '@rasm/web-ui/display/icon';
import { Duration, Match, Predicate, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { ArrowUpRight } from 'lucide';
import '#/media/pdf-sheet.css';
import { MediaStatus } from '#/media/status';
import { Asset } from '#/model/asset';

// --- [TYPES] ---------------------------------------------------------------------------

const SheetState = Schema.TaggedUnion({ Loading: {}, Ready: {}, Failed: { reason: Schema.Union([WebMediaError.fields.reason, Schema.TaggedStruct('Render', {})]) } });

const PdfSheetProps = Schema.Struct({ asset: Asset.cases.pdf, page: Asset.Sheet, expanded: Schema.Boolean });

const PdfSheetModel = Schema.Struct({ state: SheetState, attempt: Schema.Int, start: Schema.Int, page: Schema.Int });

const PdfSheetMessage = UiSchema.TaggedEnum({ Received: { event: PdfReader.Events }, ClickedRetry: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const failureText = Match.type<(typeof SheetState.cases.Failed.Type)['reason']>().pipe(
    Match.tags({ Missing: () => 'PDF not found', Unavailable: () => 'PDF failed to load', PasswordRequired: () => 'PDF is password protected', PasswordRejected: () => 'PDF is password protected', Render: () => 'Sheet failed to render' }),
    Match.orElse(() => 'Browser cannot read PDF'),
);

const canRetry = Predicate.or(Predicate.isTagged('Unavailable'), Predicate.or(Predicate.isTagged('PasswordRequired'), Predicate.isTagged('PasswordRejected')));

// --- [COMPOSITION] ---------------------------------------------------------------------

const PdfSheet = Html.component({ name: 'PdfSheet', props: PdfSheetProps, model: PdfSheetModel, message: PdfSheetMessage }).make({
    init: ($) => ({ state: SheetState.cases.Loading.make({}), attempt: 0, start: $.props.page.number, page: $.props.page.number }),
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
        ClickedRetry: ($) => $.evolve({ state: SheetState.cases.Loading.make({}), attempt: $.model.attempt + 1, start: $.model.page }),
    },
    view: (h, model) => {
        const { asset, expanded } = h.props;
        const reader = PdfReader(h, {
            key: `reader-${model.attempt}`,
            props: { source: { url: Asset.href(asset) }, page: model.start, mode: expanded ? PdfReader.Mode.cases.Full.make({ gestures: { drawingDelay: Duration.millis(400) } }) : PdfReader.Mode.cases.Preview.make({}) },
            onEmit: (event) => PdfSheetMessage.Received({ event }),
            slots: {
                actions: expanded
                    ? h.a
                          .class('quiet-link')
                          .attrs({ href: `${Asset.href(asset)}#page=${model.page}`, rel: 'noreferrer', target: '_blank' })
                          .children('Original', Icon(h, ArrowUpRight))
                    : undefined,
            },
        });
        return h.div
            .class(expanded ? 'pdf-sheet' : 'pdf-sheet-preview')
            .children(
                SheetState.match(model.state, {
                    Loading: () => undefined,
                    Ready: () => undefined,
                    Failed: ({ reason }) => MediaStatus.failure(h, { asset, message: failureText(reason), onRetry: (expanded ? canRetry : Predicate.isTagged('Unavailable'))(reason) ? PdfSheetMessage.ClickedRetry() : undefined }),
                }),
                reader,
                SheetState.guards.Loading(model.state) ? MediaStatus.loading(h) : undefined,);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfSheet };
