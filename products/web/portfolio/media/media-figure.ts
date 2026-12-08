import { Icon } from '@rasm/web-ui/icon';
import { Match, Schema } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlMount } from 'effect/ui/html';
import { Button, Dialog, Toolbar } from 'effect/ui/kit';
import { ArrowUpRight, Expand, Minus, Plus, X } from 'lucide';
import { Labels } from '#/media/labels';
import { MediaElement } from '#/media/media-element';
import { MediaStatus } from '#/media/status';
import { assetUrl } from '#/model/api';
import { Placement } from '#/model/placement';
import { SiteState } from '#/site/state';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRANSITION_NAME = 'active-media';

// --- [MODELS] --------------------------------------------------------------------------

const FigurePresentation = Schema.Literals(['expandable', 'full', 'preview', 'thumbnail']);
const TransitionPhase = Schema.Literals(['closed', 'arming-open', 'open', 'closing']);

const PanzoomProps = Schema.Struct({ href: Schema.String, reducedMotion: Schema.Boolean });
const MediaFigureProps = Schema.Struct({
    placement: Schema.toType(Placement),
    active: Schema.Boolean,
    priority: Schema.Boolean,
    presentation: FigurePresentation,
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

const LazyPanzoom = Component.lazy('Panzoom', () =>
    import('@rasm/web-ui/interaction/viewport').then(({ MediaViewport }) =>
        Html.component({
            name: 'Panzoom',
            props: PanzoomProps,
            model: MediaViewport.State,
            message: MediaViewport.Action,
            slots: ['content'] as const,
        }).make({
            init: () => MediaViewport.initial,
            update: {
                Pan: ($, action) => $.set(MediaViewport.reduce($.model, action)),
                Scale: ($, action) => $.set(MediaViewport.reduce($.model, action)),
                Reset: ($, action) => $.set(MediaViewport.reduce($.model, action)),
            },
            view: (h, model) => {
                const factor = Math.exp(0.3);
                return h.div.class('viewer-panzoom').children(
                    h.div.class('viewer-controls').children(
                        Toolbar(h, {
                            key: 'panzoom-toolbar',
                            props: { items: [{ value: 'zoom-out' }, { value: 'fit' }, { value: 'zoom-in' }] },
                            view: (tb) =>
                                tb
                                    .root(h.div)
                                    .attr('aria-label', 'Zoom')
                                    .children(
                                        Button(h, { element: tb.button({ element: h.button.key('zoom-out'), value: 'zoom-out' }), onPress: MediaViewport.Action.Scale({ factor: 1 / factor }) })
                                            .attr('aria-label', 'Zoom out')
                                            .children(Icon(h, Minus, { size: 16 })),
                                        Button(h, { element: tb.button({ element: h.button.key('fit'), value: 'fit' }), onPress: MediaViewport.Action.Reset() }).children('Fit'),
                                        Button(h, { element: tb.button({ element: h.button.key('zoom-in'), value: 'zoom-in' }), onPress: MediaViewport.Action.Scale({ factor }) })
                                            .attr('aria-label', 'Zoom in')
                                            .children(Icon(h, Plus, { size: 16 })),
                                    ),
                        }),
                        h.a.attrs({ href: h.props.href, rel: 'noreferrer', target: '_blank' }).children('Original', Icon(h, ArrowUpRight, { size: 16 })),
                    ),
                    h.div.class('viewer-stage').children(
                        h.div
                            .style(MediaViewport.style(model, { reducedMotion: h.props.reducedMotion }))
                            .onMount(MediaViewport.Mount({}))
                            .children(h.slots.content),
                    ),
                );
            },
        }),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const MediaFigure = Html.component({
    name: 'MediaFigure',
    props: MediaFigureProps,
    model: MediaFigureModel,
    message: MediaFigureMessage,
    reads: { site: { provider: SiteState.key, optional: true } },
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
        const reducedMotion = h.reads.site?.reducedMotion ?? false;
        const viewer = presentation === 'expandable' && placement.kind !== 'video' ? placement : undefined;
        const ratio = Placement.ratio(placement);
        const eager = priority || presentation === 'expandable';
        const showMedia = renderMedia && (eager || model.nearby);
        const isOpen = model.phase === 'open';
        const thumbnailOwnsTransition = viewer !== undefined && (model.phase === 'arming-open' || model.phase === 'closing');
        const framedStyle = Match.value(placement).pipe(
            Match.when({ kind: 'image', role: 'photograph', framing: { mode: 'cover' } }, ({ framing }) => ({
                framing: framing.mode,
                style: { '--media-ratio': `${ratio}`, '--focus-x': `${framing.x}`, '--focus-y': `${framing.y}` },
            })),
            Match.orElse(() => ({ framing: undefined, style: { '--media-ratio': `${ratio}` } })),
        );
        const description = placement.description === undefined ? undefined : h.details.class('media-description', 'hint').children(h.summary(Labels.descriptionLabel(placement)), h.p(placement.description));
        return h.figure
            .class('media-figure')
            .attr('data-framing', framedStyle.framing)
            .style(framedStyle.style)
            .onMount(HtmlMount.OnScreen({ rootMargin: '200px 0px' }).pipe(Mount.map((nearby) => MediaFigureMessage.ChangedNearby({ nearby }))))
            .children(
                h.div
                    .class('media-frame')
                    .style(thumbnailOwnsTransition ? { viewTransitionName: TRANSITION_NAME } : {})
                    .onMount(HtmlMount.OnScreen({}).pipe(Mount.map((visible) => MediaFigureMessage.ChangedVisible({ visible }))))
                    .children(
                        showMedia
                            ? MediaElement(h, {
                                  key: placement.asset.id,
                                  props: { active: active && model.visible, placement, presentation, priority },
                              })
                            : undefined,
                    ),
                presentation === 'thumbnail'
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
                                            h.span(placement.page.label ?? ''),
                                        )
                                  : undefined,
                              viewer === undefined
                                  ? undefined
                                  : Dialog(h, {
                                        key: 'viewer-dialog',
                                        props: { open: isOpen, id: `d${h.id('viewer')}` },
                                        onEmit: {
                                            RequestedOpen: () => MediaFigureMessage.RequestedOpen(),
                                            RequestedClose: () => MediaFigureMessage.RequestedClose(),
                                            Settled: () => undefined,
                                        },
                                        view: (dialog) =>
                                            h.div.class('viewer-trigger-host').children(
                                                dialog.trigger(h.button.class('icon-button').attrs({ id: `d${h.id('viewer-trigger')}`, 'aria-label': `Expand ${Labels.placementTitle(viewer)}` })).children(Icon(h, Expand, { size: 18, strokeWidth: 1.5 })),
                                                dialog.portal(h.div)?.children(
                                                    dialog.backdrop(h.div.class('modal-backdrop', 'viewer-backdrop')),
                                                    dialog.viewport(h.div.class('modal-viewport')).children(
                                                        dialog.popup(h.div.class('viewer-dialog')).children(
                                                            h.div
                                                                .class('viewer-header')
                                                                .children(
                                                                    dialog.title(h.h2.class('viewer-heading')).children(viewer.kind === 'pdf' ? viewer.asset.name : Labels.placementTitle(viewer)),
                                                                    dialog.close(h.button.class('icon-button').attr('aria-label', 'Close viewer')).children(Icon(h, X, { size: 24, strokeWidth: 1.5 })),
                                                                ),
                                                            viewer.kind === 'image' ? dialog.description(h.p.class('viewer-hint')).children('Scroll, pinch, or press + and − to zoom. Drag or press arrow keys to move') : undefined,
                                                            viewer.kind === 'pdf'
                                                                ? h.div
                                                                      .class('viewer-media-host')
                                                                      .style(isOpen ? { viewTransitionName: TRANSITION_NAME } : {})
                                                                      .children(
                                                                          MediaElement(h, {
                                                                              key: `expanded-${viewer.asset.id}-${viewer.page.number}`,
                                                                              props: { active: true, placement: viewer, presentation: 'expanded', priority: false },
                                                                          }),
                                                                      )
                                                                : LazyPanzoom(h, {
                                                                      key: `panzoom-${viewer.asset.id}`,
                                                                      props: {
                                                                          href: assetUrl(viewer.asset.id),
                                                                          reducedMotion,
                                                                      },
                                                                      slots: {
                                                                          content: h.div
                                                                              .class('viewer-media-frame')
                                                                              .style(isOpen ? { viewTransitionName: TRANSITION_NAME } : {})
                                                                              .children(
                                                                                  MediaElement(h, {
                                                                                      key: `expanded-${viewer.asset.id}`,
                                                                                      props: { active: true, placement: viewer, presentation: 'expanded', priority: false },
                                                                                  }),
                                                                              ),
                                                                      },
                                                                      fallback: (result) =>
                                                                          result._tag === 'Failure'
                                                                              ? MediaStatus.failure(h, { asset: viewer.asset, message: 'Viewer failed to load' })
                                                                              : h.div
                                                                                    .class('viewer-stage', 'viewer-stage-fallback')
                                                                                    .style(isOpen ? { viewTransitionName: TRANSITION_NAME } : {})
                                                                                    .children(
                                                                                        MediaElement(h, {
                                                                                            key: `fallback-${viewer.asset.id}`,
                                                                                            props: { active: true, placement: viewer, presentation: 'preview', priority: false },
                                                                                        }),
                                                                                    ),
                                                                  }),
                                                            viewer.kind === 'image' ? description : undefined,
                                                        ),
                                                    ),
                                                ),
                                            ),
                                    }),
                          ),
                          viewer?.kind === 'image' ? undefined : description,
                      ],
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaFigure };
