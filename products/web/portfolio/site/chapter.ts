import { Icon } from '@rasm/web-ui/display/icon';
import { Carousel } from '@rasm/web-ui/interaction/carousel';
import { Array, Option, Predicate, Record, Schema, String } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlMount } from 'effect/ui/html';
import { Button, DialogTrigger, Toolbar } from 'effect/ui/kit';
import { ArrowLeft, ArrowRight, Grid2x2 } from 'lucide';
import { CompositionGrid } from '#/media/composition-grid';
import { MediaFigure } from '#/media/figure';
import { Labels } from '#/model/labels';
import { Portfolio } from '#/model/portfolio';
import { SiteNavigation } from '#/site/navigation';
import { SiteState } from '#/site/state';

// --- [MODELS] --------------------------------------------------------------------------

const entrySchema: Schema.Codec<typeof Portfolio.Entry.Type> = Schema.toType(Portfolio.Entry);

class ChapterProps extends Schema.Opaque<ChapterProps>()(
    Schema.Struct({
        entry: entrySchema,
        selected: Schema.optional(Portfolio.Composition.fields.id),
    }),
) {}

const ChapterModel = Schema.Struct({
    selectedSnap: Schema.Int,
    near: Schema.Boolean,
    visible: Schema.Boolean,
    overview: SiteState.DialogPhase,
});

const ChapterMessage = UiSchema.TaggedEnum({
    ChangedNear: { near: Schema.Boolean },
    ChangedVisible: { visible: Schema.Boolean },
    SyncedSelection: { target: Schema.Int },
    MovedSlide: { slide: Schema.Int },
    OpenedOverview: {},
    ClosedOverview: {},
    PickedOverviewSlide: { slide: Schema.Int },
});

const ChapterEvents = UiSchema.TaggedEnum({
    SelectedComposition: { project: Portfolio.Entry.fields.id, composition: Schema.optional(Portfolio.Composition.fields.id) },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const LazyOverview = Component.lazy('Overview', () => import('#/site/overview').then((module) => module.Overview));

const encodeAnchor = Schema.encodeSync(SiteNavigation.Anchor);

const slideOf = (entry: (typeof Portfolio.Entry)['Type'], selected: (typeof Portfolio.Composition)['Type']['id'] | undefined) => Array.findFirstIndex(entry.compositions, ({ id }) => id === selected).pipe(Option.getOrElse(() => 0));

const selection = ({ entry }: ChapterProps, from: number, to: number) => (from === to ? [] : [ChapterEvents.SelectedComposition({ project: entry.id, composition: entry.compositions[to]?.id })]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Chapter = Html.component({
    name: 'Chapter',
    props: ChapterProps,
    model: ChapterModel,
    message: ChapterMessage,
    events: ChapterEvents,
}).make({
    init: ($) => ({ selectedSnap: slideOf($.props.entry, $.props.selected), near: false, visible: false, overview: 'idle' as const }),
    onPropsChange: (props, prev) => (props.selected === prev.selected && props.entry.compositions.length === prev.entry.compositions.length ? undefined : ChapterMessage.SyncedSelection({ target: slideOf(props.entry, props.selected) })),
    update: {
        ChangedNear: ($, { near }) => $.evolve({ near }),
        ChangedVisible: ($, { visible }) => $.evolve({ visible }),
        SyncedSelection: ($, { target }) => $.evolve({ selectedSnap: target }),
        MovedSlide: ($, { slide }) => $.evolve({ selectedSnap: slide }).emit(...selection($.props, $.model.selectedSnap, slide)),
        OpenedOverview: ($) => $.evolve({ overview: 'open' as const }),
        ClosedOverview: ($) => $.evolve({ overview: 'closed' as const }),
        PickedOverviewSlide: ($, { slide }) => $.evolve({ overview: 'closed' as const, selectedSnap: slide }).emit(...selection($.props, $.model.selectedSnap, slide)),
    },
    view: (h, model) => {
        const { entry } = h.props;
        const headingId = `chapter-${entry.id}`;
        const overviewId = `overview-${entry.id}`;
        const title = Labels.entryTitle(entry);
        const details = Record.getSomes({ Role: Option.fromUndefinedOr(entry.role), Credits: Option.fromUndefinedOr(entry.credits) });
        const meta = [entry.year, entry.location].filter(Predicate.isNotUndefined).join(' / ');
        return h.section
            .class('chapter')
            .attrs({ id: encodeAnchor(entry.id), 'aria-labelledby': headingId })
            .onMount(HtmlMount.OnScreen({ rootMargin: '700px 0px' }).pipe(Mount.map((near) => ChapterMessage.ChangedNear({ near }))))
            .children(
                h.div.class('chapter-heading').children(
                    h.div
                        .class('chapter-meta', 'eyebrow', 'meta')
                        .attr('data-stack', '2xs')
                        .children(h.span.class('ordinal').children(String.capitalize(entry.kind)), String.isNonEmpty(meta) ? h.span(meta) : undefined),
                    h.h3.class('chapter-title').attrs({ id: headingId, tabindex: '-1' }).children(title),
                    entry.cover === undefined
                        ? undefined
                        : h.div.class('chapter-cover').children(
                              MediaFigure(h, {
                                  key: `cover-${entry.cover.asset.id}`,
                                  props: { active: false, placement: entry.cover, presentation: 'thumbnail', priority: false, renderMedia: true },
                              }),
                          ),
                    entry.description === undefined ? undefined : h.p.class('chapter-lead', 'lead').children(entry.description),
                ),
                Array.match(entry.compositions, {
                    onEmpty: () => h.h4.class('chapter-empty').children('No compositions yet'),
                    onNonEmpty: (compositions) =>
                        Carousel(h, {
                            key: 'carousel',
                            props: { count: compositions.length, selected: model.selectedSnap },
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
                                                                  DialogTrigger(h, {
                                                                      element: toolbar.button({ element: h.button.class('overview-trigger').key('overview'), value: 'overview' }),
                                                                      props: { open: model.overview === 'open', popupId: overviewId },
                                                                      onPress: ChapterMessage.OpenedOverview(),
                                                                  }).children(Icon(h, { key: 'overview', props: { icon: Grid2x2 } }), 'Overview'),
                                                                  Button(h, {
                                                                      element: carousel.previous(toolbar.button({ element: h.button.class('button', 'button-ghost').key('prev'), value: 'prev' })),
                                                                      props: { disabled: carousel.first, focusableWhenDisabled: true },
                                                                  }).children(Icon(h, { key: 'previous', props: { icon: ArrowLeft, directional: true } })),
                                                                  Button(h, {
                                                                      element: carousel.next(toolbar.button({ element: h.button.class('button', 'button-ghost').key('next'), value: 'next' })),
                                                                      props: { disabled: carousel.last, focusableWhenDisabled: true },
                                                                  }).children(Icon(h, { key: 'next', props: { icon: ArrowRight, directional: true } })),
                                                              ),
                                                  }),
                                                  model.overview === 'idle'
                                                      ? undefined
                                                      : LazyOverview(h, {
                                                            key: 'overview',
                                                            props: { open: model.overview === 'open', popupId: overviewId, title, compositions, selected: model.selectedSnap },
                                                            onEmit: {
                                                                RequestedClose: () => ChapterMessage.ClosedOverview(),
                                                                Selected: ({ slide }) => ChapterMessage.PickedOverviewSlide({ slide }),
                                                            },
                                                            fallback: (result) => (result._tag === 'Failure' ? h.p.attr('role', 'alert').children('Contact sheet failed to load') : h.output.attr('data-visually-hidden', '').children('Opening contact sheet…')),
                                                        }),
                                                  carousel.status(h.span.attr('data-visually-hidden', '')),
                                              ]
                                            : undefined,
                                        carousel.viewport(h.div.class('carousel-viewport')).children(
                                            compositions.map((composition, slide) =>
                                                carousel.slide(h.div.key(composition.id), slide).children(
                                                    CompositionGrid(h, {
                                                        active: model.visible && slide === model.selectedSnap,
                                                        composition,
                                                        presentation: 'expandable',
                                                        renderMedia: model.near && Math.abs(slide - model.selectedSnap) <= 1,
                                                    }),
                                                ),
                                            ),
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
