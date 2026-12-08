import { Icon } from '@rasm/web-ui/icon';
import { Array, Effect, Option, Predicate, Queue, Record, Ref, Schema, Stream, String } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlMount } from 'effect/ui/html';
import { Button, DialogTrigger, Toolbar } from 'effect/ui/kit';
import EmblaCarousel from 'embla-carousel';
import { ArrowLeft, ArrowRight, Grid2x2 } from 'lucide';
import { CompositionGrid } from '#/media/composition-grid';
import { Labels } from '#/media/labels';
import { MediaFigure } from '#/media/media-figure';
import { Composition, Entry } from '#/model/portfolio';
import { SiteState } from '#/site/state';

// --- [MODELS] --------------------------------------------------------------------------

class ChapterProps extends Schema.Opaque<ChapterProps>()(
    Schema.Struct({
        entry: Schema.toType(Entry),
        selected: Schema.optional(Composition.fields.id),
        reducedMotion: Schema.Boolean,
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
    SelectedComposition: { project: Entry.fields.id, composition: Schema.optional(Composition.fields.id) },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const LazyOverview = Component.lazy('Overview', () => import('#/site/overview').then((module) => module.Overview));

const allowDrag = (_api: unknown, { detail }: { readonly detail: Event }): boolean => !detail.composedPath().some((node) => node instanceof HTMLAnchorElement || node instanceof HTMLButtonElement || node instanceof HTMLVideoElement);

const carousel = { reducedMotion: Schema.Boolean, slideCount: Schema.Int, target: Schema.Int };

const options = ({ reducedMotion, target }: { readonly reducedMotion: boolean; readonly target: number }) => ({ align: 'start' as const, startSnap: target, ...(reducedMotion ? { duration: 0 } : {}) });

const MountEmbla = Mount.makeStream('EmblaCarousel', { args: carousel }, (viewport: HTMLDivElement, initial, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const latest = yield* Ref.make(initial);
            const api = yield* Effect.acquireRelease(
                Effect.sync(() => EmblaCarousel(viewport, options(initial))),
                (instance) => Effect.sync(() => instance.destroy()),
            );
            yield* changes.pipe(
                Stream.mapAccum(
                    () => initial,
                    (previous, next) => [next, [{ previous, next }]],
                ),
                Stream.runForEach(({ previous, next }) =>
                    Ref.set(latest, next).pipe(
                        Effect.andThen(
                            Effect.sync(() => {
                                if (previous.reducedMotion !== next.reducedMotion || previous.slideCount !== next.slideCount) {
                                    api.reInit(options(next));
                                }
                                if (next.target !== api.selectedSnap()) {
                                    api.goTo(next.target);
                                }
                            }),
                        ),
                    ),
                ),
                Effect.forkScoped,
            );
            return Stream.callback<number>((queue) =>
                Effect.acquireRelease(
                    Effect.sync(() => {
                        const selected = () => {
                            Queue.offerUnsafe(queue, api.selectedSnap());
                        };
                        const released = () => {
                            if (Ref.getUnsafe(latest).reducedMotion) {
                                api.goTo(api.selectedSnap(), true);
                            }
                        };
                        api.on('select', selected).on('pointerdown', allowDrag).on('pointerup', released);
                        return { selected, released };
                    }),
                    ({ selected, released }) =>
                        Effect.sync(() => {
                            api.off('select', selected).off('pointerdown', allowDrag).off('pointerup', released);
                        }),
                ),
            );
        }),
    ),
);

const slideOf = (entry: Entry, selected: Composition['id'] | undefined) => Array.findFirstIndex(entry.compositions, ({ id }) => id === selected).pipe(Option.getOrElse(() => 0));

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
        const { entry, reducedMotion } = h.props;
        const headingId = `chapter-${entry.id}`;
        const overviewId = `overview-${entry.id}`;
        const title = Labels.entryTitle(entry);
        const details = Record.getSomes({ Role: Option.fromUndefinedOr(entry.role), Credits: Option.fromUndefinedOr(entry.credits) });
        const bounds = { first: model.selectedSnap === 0, last: model.selectedSnap === entry.compositions.length - 1 };
        return h.section
            .class('chapter')
            .attrs({ 'aria-labelledby': headingId, 'data-chapter-id': entry.id })
            .onMount(HtmlMount.OnScreen({ rootMargin: '700px 0px' }).pipe(Mount.map((near) => ChapterMessage.ChangedNear({ near }))))
            .children(
                h.div.class('chapter-heading').children(
                    h.div.class('chapter-meta', 'eyebrow').children(h.span.class('ordinal').children(String.capitalize(entry.kind)), h.span([entry.year, entry.location].filter(Predicate.isNotUndefined).join(' / '))),
                    h.h3.class('chapter-title').attrs({ id: headingId, tabindex: '-1' }).children(title),
                    entry.cover === undefined
                        ? undefined
                        : h.div.class('chapter-cover').children(
                              MediaFigure(h, {
                                  key: `cover-${entry.cover.asset.id}`,
                                  props: { active: false, placement: entry.cover, presentation: 'thumbnail', priority: false, renderMedia: true },
                              }),
                          ),
                    h.p.class('chapter-lead', 'lead').children(entry.description ?? ''),
                ),
                entry.compositions.length > 0
                    ? h.section
                          .class('carousel')
                          .attrs({ 'aria-label': `${title} compositions`, 'aria-roledescription': 'carousel' })
                          .onMount(HtmlMount.OnScreen({}).pipe(Mount.map((visible) => ChapterMessage.ChangedVisible({ visible }))))
                          .children(
                              entry.compositions.length > 1
                                  ? [
                                        Toolbar(h, {
                                            key: 'carousel-toolbar',
                                            props: { items: [{ value: 'overview' }, { value: 'prev', disabled: bounds.first }, { value: 'next', disabled: bounds.last }] },
                                            view: (toolbar) =>
                                                toolbar
                                                    .root(h.div.class('carousel-toolbar'))
                                                    .attr('aria-label', `${title} composition controls`)
                                                    .children(
                                                        DialogTrigger(h, {
                                                            element: toolbar.button({ element: h.button.class('overview-trigger').key('overview'), value: 'overview' }),
                                                            props: { open: model.overview === 'open', popupId: overviewId },
                                                            onPress: ChapterMessage.OpenedOverview(),
                                                        }).children(Icon(h, Grid2x2, { size: 16, strokeWidth: 1.5 }), 'Overview'),
                                                        Button(h, {
                                                            element: toolbar.button({ element: h.button.class('button', 'button-ghost').key('prev'), value: 'prev' }),
                                                            props: { disabled: bounds.first, focusableWhenDisabled: true },
                                                            onPress: ChapterMessage.MovedSlide({ slide: model.selectedSnap - 1 }),
                                                        })
                                                            .attr('aria-label', 'Previous composition')
                                                            .children(Icon(h, ArrowLeft, { size: 20, strokeWidth: 1.5 })),
                                                        Button(h, {
                                                            element: toolbar.button({ element: h.button.class('button', 'button-ghost').key('next'), value: 'next' }),
                                                            props: { disabled: bounds.last, focusableWhenDisabled: true },
                                                            onPress: ChapterMessage.MovedSlide({ slide: model.selectedSnap + 1 }),
                                                        })
                                                            .attr('aria-label', 'Next composition')
                                                            .children(Icon(h, ArrowRight, { size: 20, strokeWidth: 1.5 })),
                                                    ),
                                        }),
                                        model.overview === 'idle'
                                            ? undefined
                                            : LazyOverview(h, {
                                                  key: 'overview',
                                                  props: { open: model.overview === 'open', popupId: overviewId, title, compositions: entry.compositions, selected: model.selectedSnap },
                                                  onEmit: {
                                                      RequestedClose: () => ChapterMessage.ClosedOverview(),
                                                      Selected: ({ slide }) => ChapterMessage.PickedOverviewSlide({ slide }),
                                                  },
                                                  fallback: (result) => (result._tag === 'Failure' ? h.p.attr('role', 'alert').children('Contact sheet failed to load') : h.output.class('sr-only').children('Opening contact sheet…')),
                                              }),
                                        h.span
                                            .class('sr-only')
                                            .attrs({ 'aria-atomic': 'true', 'aria-live': 'polite' })
                                            .children(`Composition ${model.selectedSnap + 1} of ${entry.compositions.length}`),
                                    ]
                                  : undefined,
                              h.div
                                  .class('carousel-viewport')
                                  .onMount(MountEmbla({ reducedMotion, slideCount: entry.compositions.length, target: model.selectedSnap }).pipe(Mount.map((slide) => ChapterMessage.MovedSlide({ slide }))))
                                  .children(
                                      h.div.class('carousel-track').children(
                                          entry.compositions.map((composition, slide) =>
                                              h.fieldset
                                                  .key(composition.id)
                                                  .attrs({
                                                      'aria-label': `${slide + 1} of ${entry.compositions.length}`,
                                                      'aria-roledescription': 'slide',
                                                      inert: slide === model.selectedSnap ? undefined : '',
                                                  })
                                                  .children(
                                                      h.legend.class('sr-only').children(`${slide + 1} of ${entry.compositions.length}`),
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
                          )
                    : h.h4.class('chapter-empty').children('No compositions yet'),
                Record.isEmptyReadonlyRecord(details) ? undefined : h.dl.class('chapter-details').children(Record.collect(details, (label, value) => h.div.key(label).children(h.dt(label), h.dd(value)))),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Chapter };
