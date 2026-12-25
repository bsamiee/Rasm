import { Icon } from '@rasm/web-ui/display/icon';
import { Carousel } from '@rasm/web-ui/interaction/carousel';
import { Array, Option, Predicate, Record, Schema, String } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlMount } from 'effect/ui/html';
import { Button, DialogTrigger, Toolbar } from 'effect/ui/kit';
import { ArrowLeft, ArrowRight, Grid2x2 } from 'lucide';
import { CompositionGrid } from '#/media/composition-grid';
import { MediaFigure } from '#/media/figure';
import { MediaStatus } from '#/media/status';
import { Labels } from '#/model/labels';
import { Portfolio, PortfolioComposition } from '#/model/portfolio';
import { SiteRoute } from '#/site/route';

// --- [TYPES] ---------------------------------------------------------------------------

const entrySchema: Schema.Codec<typeof Portfolio.Entry.Type> = Schema.toType(Portfolio.Entry);

const ChapterProps = Schema.Struct({ entry: entrySchema, selected: Schema.optional(PortfolioComposition.fields.id), overview: Schema.Literals(['idle', 'open', 'closed']) });

const ChapterModel = Schema.Struct({ near: Schema.Boolean, visible: Schema.Boolean, attempt: Schema.Int });

const ChapterMessage = UiSchema.TaggedEnum({ ChangedNear: { near: Schema.Boolean }, ChangedVisible: { visible: Schema.Boolean }, MovedSlide: { slide: Schema.Int }, PressedOverview: {}, RequestedClose: {}, PickedOverviewSlide: { slide: Schema.Int }, ClickedRetry: {} });

const ChapterEvents = UiSchema.TaggedEnum({ SelectedComposition: { project: Portfolio.Entry.fields.id, composition: Schema.optional(PortfolioComposition.fields.id) }, OpenedOverview: { project: Portfolio.Entry.fields.id, composition: Schema.optional(PortfolioComposition.fields.id) }, ClosedOverview: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const LazyOverview = Component.lazy('Overview', () => import('#/site/overview').then((module) => module.Overview));

const findSlide = ({ entry, selected }: typeof ChapterProps.Type) => Array.findFirstIndex(entry.compositions, ({ id }) => id === selected).pipe(Option.getOrElse(() => 0));

const slideAt = ({ entry }: typeof ChapterProps.Type, slide: number) => ({ project: entry.id, composition: entry.compositions[slide]?.id });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Chapter = Html.component({ name: 'Chapter', props: ChapterProps, model: ChapterModel, message: ChapterMessage, events: ChapterEvents }).make({
    init: () => ({ near: false, visible: false, attempt: 0 }),
    update: {
        ChangedNear: ($, { near }) => $.evolve({ near }),
        ChangedVisible: ($, { visible }) => $.evolve({ visible }),
        MovedSlide: ($, { slide }) => $.emit(...(slide === findSlide($.props) ? [] : [ChapterEvents.SelectedComposition(slideAt($.props, slide))])),
        PressedOverview: ($) => $.emit(ChapterEvents.OpenedOverview(slideAt($.props, findSlide($.props)))),
        RequestedClose: ($) => $.emit(ChapterEvents.ClosedOverview()),
        PickedOverviewSlide: ($, { slide }) => $.emit(slide === findSlide($.props) ? ChapterEvents.ClosedOverview() : ChapterEvents.SelectedComposition(slideAt($.props, slide))),
        ClickedRetry: ($) => $.evolve({ attempt: $.model.attempt + 1 }),
    },
    view: (h, model) => {
        const { entry, overview } = h.props;
        const selected = findSlide(h.props);
        const headingId = SiteRoute.heading(entry);
        const overviewId = `overview-${entry.id}`;
        const title = Labels.entryTitle(entry);
        const details = Record.getSomes({ Role: Option.fromUndefinedOr(entry.role), Credits: Option.fromUndefinedOr(entry.credits) });
        const meta = [entry.year, entry.location].filter(Predicate.isNotUndefined).join(' / ');
        return h.section
            .class('chapter')
            .attrs({ id: SiteRoute.anchor(entry), 'aria-labelledby': headingId })
            .onMount(HtmlMount.OnScreen({ rootMargin: '700px 0px' }).pipe(Mount.map((near) => ChapterMessage.ChangedNear({ near }))))
            .children(
                h.div.class('chapter-heading').children(
                    h.div
                        .class('chapter-meta', 'eyebrow', 'meta')
                        .attr('data-stack', '2xs')
                        .children(h.span.class('ordinal').children(String.capitalize(entry.kind)), String.isNonEmpty(meta) ? h.span(meta) : undefined),
                    h.h3.class('chapter-title').attrs({ id: headingId, tabindex: '-1' }).children(title),
                    entry.cover === undefined ? undefined : h.div.class('chapter-cover').children(MediaFigure(h, { key: `cover-${entry.cover.asset.id}`, props: { active: false, placement: entry.cover, presentation: 'thumbnail', priority: false, renderMedia: true } })),
                    entry.description === undefined ? undefined : h.p.class('chapter-lead', 'lead').children(entry.description),
                ),
                Array.match(entry.compositions, {
                    onEmpty: () => h.h4.class('chapter-empty').children('No compositions yet'),
                    onNonEmpty: (compositions) =>
                        Carousel(h, {
                            key: 'carousel',
                            props: { count: compositions.length, selected },
                            onEmit: { Moved: ({ index }) => ChapterMessage.MovedSlide({ slide: index }) },
                            view: (carousel) =>
                                carousel
                                    .root(h.section.class('carousel'))
                                    .attr('aria-label', `${title} compositions`)
                                    .onMount(HtmlMount.OnScreen({}).pipe(Mount.map((visible) => ChapterMessage.ChangedVisible({ visible }))))
                                    .children(
                                        compositions.length > 1
                                            ? [
                                                  Toolbar(h, {
                                                      key: 'carousel-toolbar',
                                                      props: { items: [{ value: 'overview' }, { value: 'prev', disabled: carousel.first }, { value: 'next', disabled: carousel.last }] },
                                                      view: (toolbar) =>
                                                          toolbar
                                                              .root(h.div.class('carousel-toolbar'))
                                                              .attr('aria-label', `${title} composition controls`)
                                                              .children(
                                                                  DialogTrigger(h, { element: toolbar.button({ element: h.button.class('overview-trigger').key('overview'), value: 'overview' }), props: { open: overview === 'open', popupId: overviewId }, onPress: ChapterMessage.PressedOverview() }).children(
                                                                      Icon(h, { key: 'overview', props: { icon: Grid2x2 } }),
                                                                      'Overview',
                                                                  ),
                                                                  Button(h, { element: carousel.previous(toolbar.button({ element: h.button.class('button', 'button-ghost').key('prev'), value: 'prev' })), props: { disabled: carousel.first, focusableWhenDisabled: true } }).children(
                                                                      Icon(h, { key: 'previous', props: { icon: ArrowLeft, directional: true } }),
                                                                  ),
                                                                  Button(h, { element: carousel.next(toolbar.button({ element: h.button.class('button', 'button-ghost').key('next'), value: 'next' })), props: { disabled: carousel.last, focusableWhenDisabled: true } }).children(
                                                                      Icon(h, { key: 'next', props: { icon: ArrowRight, directional: true } }),
                                                                  ),
                                                              ),
                                                  }),
                                                  overview === 'idle'
                                                      ? undefined
                                                      : LazyOverview(h, {
                                                            key: `overview-${model.attempt}`,
                                                            props: { open: overview === 'open', popupId: overviewId, title, compositions, selected },
                                                            onEmit: { RequestedClose: () => ChapterMessage.RequestedClose(), Selected: ({ slide }) => ChapterMessage.PickedOverviewSlide({ slide }) },
                                                            fallback: (result) =>
                                                                result._tag === 'Failure'
                                                                    ? h.div.attrs({ role: 'alert', 'data-row': '', hidden: overview === 'open' ? undefined : '' }).children(h.span('Contact sheet failed to load'), MediaStatus.retry(h, { attempt: model.attempt, onRetry: ChapterMessage.ClickedRetry() }))
                                                                    : h.output.attr('data-visually-hidden', '').children('Opening contact sheet…'),
                                                        }),
                                                  carousel.status(h.span.attr('data-visually-hidden', '')),
                                              ]
                                            : undefined,
                                        carousel
                                            .viewport(h.div.class('carousel-viewport'))
                                            .children(
                                                compositions.map((composition, slide) => carousel.slide(h.div.key(composition.id), slide).children(CompositionGrid(h, { active: model.visible && slide === selected, composition, presentation: 'expandable', renderMedia: model.near && Math.abs(slide - selected) <= 1 }))),
                                            ),
                                    ),
                        }),
                }),
                Record.isEmptyReadonlyRecord(details)
                    ? undefined
                    : h.dl
                          .class('chapter-details', 'caption')
                          .attr('data-row', '')
                          .children(Record.collect(details, (label, value) => h.div.key(label).children(h.dt.class('eyebrow', 'meta').children(label), h.dd(value)))),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Chapter };
