import { TransitionPattern } from '@rasm/web-motion/transition-pattern';
import { Icon } from '@rasm/web-ui/display/icon';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { OverlayDialog } from '@rasm/web-ui/overlays/dialog';
import { Predicate, Schema } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlMount } from 'effect/ui/html';
import { DialogTrigger } from 'effect/ui/kit';
import { Expand } from 'lucide';
import { PlacementMedia } from '#/media/placement-media';
import { MediaStatus } from '#/media/status';
import { Labels } from '#/model/labels';
import { Placement } from '#/model/placement';

// --- [VALUES] --------------------------------------------------------------------------

const Trigger = Html.ref('ViewerTrigger', 'button');

// --- [TYPES] ---------------------------------------------------------------------------

const PlacementFigureProps = Schema.Struct({
    placement: Schema.toType(Placement),
    active: Schema.Boolean,
    priority: Schema.optionalKey(Schema.Boolean),
    presentation: PlacementMedia.Presentation.pick(['expandable', 'full', 'preview', 'thumbnail']),
    renderMedia: Schema.optionalKey(Schema.Boolean),
    open: Schema.optionalKey(Schema.Boolean),
});

const PlacementFigureModel = Schema.Struct({ viewer: Schema.Literals(['closed', 'moving', 'open']), attempt: Schema.Int, near: Schema.Boolean, visible: Schema.Boolean });

const PlacementFigureMessage = UiSchema.TaggedEnum({ ChangedNear: { near: Schema.Boolean }, ChangedVisible: { visible: Schema.Boolean }, RequestedOpen: {}, ChangedOpen: { open: Schema.Boolean }, Opened: {}, RequestedClose: {}, Closed: {}, ClickedRetry: {} });

const PlacementFigureEvents = UiSchema.TaggedEnum({ RequestedOpen: {}, RequestedClose: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const transition = (owned: boolean) => (owned ? TransitionPattern.style('container-transform', 'active-media') : {});

const LazyImageViewer = Component.lazy('ImageViewer', () => import('#/media/image-viewer').then((module) => module.ImageViewer));

// --- [COMPOSITION] ---------------------------------------------------------------------

const PlacementFigure = Html.component({ name: 'PlacementFigure', props: PlacementFigureProps, model: PlacementFigureModel, message: PlacementFigureMessage, events: PlacementFigureEvents, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => ({ viewer: 'closed' as const, attempt: 0, near: false, visible: false }),
    onPropsChange: ({ open }, previous) => (open === undefined || open === previous.open ? undefined : PlacementFigureMessage.ChangedOpen({ open })),
    update: ($, message) => {
        const open = () => $.evolve({ viewer: 'moving' as const }).run(HtmlCommand.focus(Trigger, () => PlacementFigureMessage.Opened()));
        const close = () =>
            $.evolve({ viewer: 'moving' as const })
                .viewTransition()
                .run(HtmlCommand.waitForPaint(() => PlacementFigureMessage.Closed()));
        return PlacementFigureMessage.match(message, {
            ChangedNear: ({ near }) => $.evolve({ near }),
            ChangedVisible: ({ visible }) => $.evolve({ visible }),
            RequestedOpen: (event) => ($.props.open === undefined ? open() : $.emit(event)),
            RequestedClose: (event) => ($.props.open === undefined ? close() : $.emit(event)),
            ChangedOpen: (changed) => (changed.open ? open() : close()),
            Opened: () => $.evolve({ viewer: $.props.open === false ? ('closed' as const) : ('open' as const) }).viewTransition(),
            Closed: () => $.evolve({ viewer: $.props.open === true ? ('open' as const) : ('closed' as const) }),
            ClickedRetry: () => $.evolve({ attempt: $.model.attempt + 1 }),
        });
    },
    view: (h, model) => {
        const { placement, active, presentation, priority = false, renderMedia = true } = h.props;
        const { decorative, expands } = PlacementMedia.presentations[presentation];
        const viewed = expands && placement.kind !== 'video' ? placement : undefined;
        const open = model.viewer === 'open';
        const popupId = `d${h.id('viewer')}`;
        const drawMedia = (mediaPresentation: typeof PlacementMedia.Presentation.Type) => PlacementMedia(h, { key: `${mediaPresentation}-${placement.asset.id}`, props: { active: true, placement, presentation: mediaPresentation } });
        const description = placement.description === undefined ? undefined : h.details.class('media-description', 'hint').children(h.summary(Placement.descriptionLabel(placement)), h.p.attr('data-scroll', '').children(placement.description));
        const sheet =
            placement.kind === 'pdf'
                ? h.span
                      .class('sheet-number')
                      .attr('data-row', '')
                      .children(
                          h.span(placement.asset.name),
                          h.span
                              .class('eyebrow')
                              .children(
                                  h.span.attr('data-visually-hidden', '').children('Sheet '),
                                  h.span.class('accent').children(Labels.format.paddedNumber(placement.page.number, placement.asset.pages.length)),
                                  h.span.attr('aria-hidden', 'true').children('/'),
                                  h.span.attr('data-visually-hidden', '').children(' of '),
                                  h.span(Labels.format.paddedNumber(placement.asset.pages.length)),
                              ),
                          placement.page.label === undefined ? undefined : h.span(placement.page.label),
                      )
                : undefined;
        const viewer =
            viewed &&
            h.div.class('viewer-trigger').children(
                DialogTrigger(h, {
                    element: h.button
                        .ref(Trigger)
                        .class('icon-button')
                        .attrs({ 'aria-label': `Expand ${Placement.title(viewed)}`, 'data-center': '' }),
                    props: { open, popupId },
                    onPress: PlacementFigureMessage.RequestedOpen(),
                }).children(Icon(h, Expand)),
                OverlayDialog(h, {
                    key: 'viewer-dialog',
                    open,
                    id: popupId,
                    placement: 'full',
                    title: viewed.kind === 'pdf' ? viewed.asset.name : Placement.title(viewed),
                    description: viewed.kind === 'pdf' ? undefined : 'Pinch, Control-scroll, or press + and − to zoom. Drag or press arrow keys to move',
                    onOpen: () => PlacementFigureMessage.RequestedClose(),
                    children: () =>
                        viewed.kind === 'pdf'
                            ? h.div.class('viewer').attr('data-stack', '2xs').style(transition(open)).children(drawMedia('expanded'))
                            : h.div
                                  .class('viewer')
                                  .attr('data-stack', '2xs')
                                  .children(
                                      LazyImageViewer(h, {
                                          key: `viewer-${viewed.asset.id}-${model.attempt}`,
                                          props: { asset: viewed.asset },
                                          slots: { content: h.div.attr('data-center', '').style(transition(open)).children(drawMedia('expanded')) },
                                          fallback: (result) =>
                                              result._tag === 'Failure'
                                                  ? MediaStatus.failure(h, { asset: viewed.asset, message: 'Viewer failed to load', attempt: model.attempt, onRetry: PlacementFigureMessage.ClickedRetry() })
                                                  : h.div.class('viewer-stage').attr('data-center', '').style(transition(open)).children(drawMedia('preview')),
                                      }),
                                      description,
                                  ),
                }),
            );
        const caption = [placement.caption === undefined ? undefined : h.span(placement.caption), sheet, viewer];
        return h.figure
            .class('placement-figure')
            .attr('data-framing', placement.kind === 'image' && placement.role === 'photograph' && placement.framing.mode === 'cover' ? 'cover' : undefined)
            .style({ '--media-aspect-ratio': `${Placement.aspectRatio(placement)}` })
            .onMount(HtmlMount.OnScreen({ rootMargin: '100% 0px' }).pipe(Mount.map((near) => PlacementFigureMessage.ChangedNear({ near }))))
            .children(
                h.div
                    .class('placement-frame')
                    .attr('data-center', '')
                    .style(transition(model.viewer === 'moving'))
                    .onMount(HtmlMount.OnScreen({}).pipe(Mount.map((visible) => PlacementFigureMessage.ChangedVisible({ visible }))))
                    .children(renderMedia && (priority || expands || model.near || placement.kind === 'image') ? PlacementMedia(h, { key: placement.asset.id, props: { active: active && model.visible, placement, presentation, priority } }) : undefined),
                ...(decorative ? [] : [caption.some(Predicate.isNotUndefined) ? h.figcaption.class('hint').children(...caption) : undefined, viewed?.kind === 'image' ? undefined : description]),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PlacementFigure };
