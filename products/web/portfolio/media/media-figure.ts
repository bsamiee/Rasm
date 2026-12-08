import { Icon } from '@rasm/web-ui/display/icon';
import { Dialog } from '@rasm/web-ui/overlay/dialog';
import { Match, Schema } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlMount } from 'effect/ui/html';
import { DialogTrigger } from 'effect/ui/kit';
import { Expand } from 'lucide';
import { Labels } from '#/media/labels';
import { MediaElement } from '#/media/media-element';
import { MediaStatus } from '#/media/status';
import { Placement } from '#/model/placement';

// --- [MODELS] --------------------------------------------------------------------------

const TransitionPhase = Schema.Literals(['closed', 'arming-open', 'open', 'closing']);

const MediaFigureProps = Schema.Struct({
    placement: Schema.toType(Placement),
    active: Schema.Boolean,
    priority: Schema.Boolean,
    presentation: MediaElement.Presentation.pick(['expandable', 'full', 'preview', 'thumbnail']),
    renderMedia: Schema.Boolean,
});

const MediaFigureModel = Schema.Struct({
    phase: TransitionPhase,
    nearby: Schema.Boolean,
    visible: Schema.Boolean,
});

const MediaFigureMessage = UiSchema.TaggedEnum({
    ChangedNearby: { nearby: Schema.Boolean },
    ChangedVisible: { visible: Schema.Boolean },
    RequestedOpen: {},
    ArmedOpen: {},
    RequestedClose: {},
    DisarmedClose: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const transition = (owned: boolean) => (owned ? { viewTransitionName: 'active-media' } : {});

const LazyPanzoom = Component.lazy('Panzoom', () => import('#/media/panzoom').then((module) => module.Panzoom));

// --- [COMPOSITION] ---------------------------------------------------------------------

const MediaFigure = Html.component({
    name: 'MediaFigure',
    props: MediaFigureProps,
    model: MediaFigureModel,
    message: MediaFigureMessage,
}).make({
    init: () => ({ phase: 'closed' as const, nearby: false, visible: false }),
    update: {
        ChangedNearby: ($, { nearby }) => $.evolve({ nearby }),
        ChangedVisible: ($, { visible }) => $.evolve({ visible }),
        RequestedOpen: ($) => ($.model.phase === 'closed' ? $.evolve({ phase: 'arming-open' as const }).run(HtmlCommand.waitForPaint(() => MediaFigureMessage.ArmedOpen())) : $.model),
        ArmedOpen: ($) => ($.model.phase === 'arming-open' ? $.evolve({ phase: 'open' as const }).viewTransition(['media-expand']) : $.model),
        RequestedClose: ($) =>
            $.model.phase === 'open'
                ? $.evolve({ phase: 'closing' as const })
                      .viewTransition(['media-collapse'])
                      .run(HtmlCommand.waitForPaint(() => MediaFigureMessage.DisarmedClose()))
                : $.model,
        DisarmedClose: ($) => ($.model.phase === 'closing' ? $.evolve({ phase: 'closed' as const }) : $.model),
    },
    view: (h, model) => {
        const { placement, active, presentation, priority, renderMedia } = h.props;
        const { decorative, expands } = MediaElement.presentations[presentation];
        const viewer = expands && placement.kind !== 'video' ? placement : undefined;
        const ratio = Placement.ratio(placement);
        const eager = priority || expands;
        const showMedia = renderMedia && (eager || model.nearby);
        const isOpen = model.phase === 'open';
        const thumbnailOwnsTransition = viewer !== undefined && (model.phase === 'arming-open' || model.phase === 'closing');
        const framing = Match.value(placement).pipe(
            Match.when({ kind: 'image', role: 'photograph', framing: { mode: 'cover' } }, ({ framing: { mode } }) => mode),
            Match.orElse(() => undefined),
        );
        const popupId = `d${h.id('viewer')}`;
        const expanded = (key: string, shown: typeof MediaElement.Presentation.Type) => MediaElement(h, { key, props: { active: true, placement, presentation: shown, priority: false } });
        const description = placement.description === undefined ? undefined : h.details.class('media-description', 'hint').children(h.summary(Labels.descriptionLabel(placement)), h.p(placement.description));
        return h.figure
            .class('media-figure')
            .attr('data-framing', framing)
            .style({ '--media-ratio': `${ratio}` })
            .onMount(HtmlMount.OnScreen({ rootMargin: '200px 0px' }).pipe(Mount.map((nearby) => MediaFigureMessage.ChangedNearby({ nearby }))))
            .children(
                h.div
                    .class('media-frame')
                    .style(transition(thumbnailOwnsTransition))
                    .onMount(HtmlMount.OnScreen({}).pipe(Mount.map((visible) => MediaFigureMessage.ChangedVisible({ visible }))))
                    .children(
                        showMedia
                            ? MediaElement(h, {
                                  key: placement.asset.id,
                                  props: { active: active && model.visible, placement, presentation, priority },
                              })
                            : undefined,
                    ),
                decorative
                    ? undefined
                    : [
                          h.figcaption(
                              placement.caption === undefined ? undefined : h.span(placement.caption),
                              placement.kind === 'pdf'
                                  ? h.span
                                        .class('sheet-number')
                                        .children(
                                            h.span(placement.asset.name),
                                            h.span(
                                                h.span.class('sr-only').children('Sheet '),
                                                h.span(Labels.format.numeral(placement.page.number, placement.asset.pages.length)),
                                                h.span.attr('aria-hidden', 'true').children('/'),
                                                h.span.class('sr-only').children(' of '),
                                                h.span(Labels.format.numeral(placement.asset.pages.length)),
                                            ),
                                            placement.page.label === undefined ? undefined : h.span(placement.page.label),
                                        )
                                  : undefined,
                              viewer === undefined
                                  ? undefined
                                  : h.div.class('viewer-trigger-host').children(
                                        DialogTrigger(h, {
                                            element: h.button.class('icon-button').attr('aria-label', `Expand ${Labels.placementTitle(viewer)}`),
                                            props: { open: isOpen, popupId },
                                            onPress: MediaFigureMessage.RequestedOpen(),
                                        }).children(Icon(h, { key: 'expand', props: { icon: Expand } })),
                                        Dialog(h, {
                                            key: 'viewer-dialog',
                                            props: { open: isOpen, id: popupId, title: viewer.kind === 'pdf' ? viewer.asset.name : Labels.placementTitle(viewer), ...(viewer.kind === 'image' ? { description: 'Pinch, Control-scroll, or press + and − to zoom. Drag or press arrow keys to move' } : {}) },
                                            onEmit: { RequestedClose: () => MediaFigureMessage.RequestedClose(), Settled: () => undefined },
                                            slots: {
                                                body: h.div.class('viewer').children(
                                                    viewer.kind === 'pdf'
                                                        ? h.div
                                                              .class('viewer-media-host')
                                                              .style(transition(isOpen))
                                                              .children(expanded(`expanded-${viewer.asset.id}-${viewer.page.number}`, 'expanded'))
                                                        : LazyPanzoom(h, {
                                                              key: `panzoom-${viewer.asset.id}`,
                                                              props: { href: viewer.asset.href },
                                                              slots: {
                                                                  content: h.div
                                                                      .class('viewer-media-frame')
                                                                      .style(transition(isOpen))
                                                                      .children(expanded(`expanded-${viewer.asset.id}`, 'expanded')),
                                                              },
                                                              fallback: (result) =>
                                                                  result._tag === 'Failure'
                                                                      ? MediaStatus.failure(h, { asset: viewer.asset, message: 'Viewer failed to load' })
                                                                      : h.div
                                                                            .class('viewer-stage', 'viewer-stage-fallback')
                                                                            .style(transition(isOpen))
                                                                            .children(expanded(`fallback-${viewer.asset.id}`, 'preview')),
                                                          }),
                                                    viewer.kind === 'image' ? description : undefined,
                                                ),
                                            },
                                        }),
                                    ),
                          ),
                          viewer?.kind === 'image' ? undefined : description,
                      ],
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaFigure };
