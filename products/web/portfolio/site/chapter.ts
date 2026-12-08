import { Icon } from '@rasm/web-ui/icon';
import { type Cause, Effect, Option, Predicate, Queue, Record, Schema, Stream, String } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlMount } from 'effect/ui/html';
import { Button, DialogTrigger, Toolbar } from 'effect/ui/kit';
import EmblaCarousel from 'embla-carousel';
import { ArrowLeft, ArrowRight, Grid2x2 } from 'lucide';
import { CompositionGrid } from '#/media/composition-grid';
import { Labels } from '#/media/labels';
import { MediaFigure } from '#/media/media-figure';
import { Composition } from '#/model/placement';
import { Entry } from '#/model/portfolio';
import { SiteState } from '#/site/state';

// --- [MODELS] --------------------------------------------------------------------------

const CarouselAction = Schema.TaggedUnion({
    Prev: {},
    Next: {},
    GoTo: { slide: Schema.Int, instant: Schema.Boolean },
});

const carouselMountArgs = {
    reducedMotion: Schema.Boolean,
    slideCount: Schema.Int,
    targetSlide: Schema.Int,
    actionSeq: Schema.Int,
    action: Schema.NullOr(CarouselAction),
};

class CarouselSnapshot extends Schema.Opaque<CarouselSnapshot>()(
    Schema.Struct({
        selectedSnap: Schema.Int,
        canGoToPrev: Schema.Boolean,
        canGoToNext: Schema.Boolean,
        fromUser: Schema.Boolean,
    }),
) {}

const ChapterProps = Schema.Struct({
    entry: Schema.toType(Entry),
    selected: Schema.optional(Composition.fields.id),
    reducedMotion: Schema.Boolean,
});

const ChapterModel = Schema.Struct({
    selectedSnap: Schema.Int,
    canGoToPrev: Schema.Boolean,
    canGoToNext: Schema.Boolean,
    near: Schema.Boolean,
    visible: Schema.Boolean,
    overview: SiteState.DialogPhase,
    actionSeq: Schema.Int,
    action: Schema.NullOr(CarouselAction),
});

const ChapterMessage = UiSchema.TaggedEnum({
    ChangedNear: { near: Schema.Boolean },
    ChangedVisible: { visible: Schema.Boolean },
    SyncedCarousel: { snapshot: CarouselSnapshot },
    SyncedSelection: { target: Schema.Int },
    IssuedCarousel: { action: CarouselAction },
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

const emblaOptions = (reduced: boolean) => ({ align: 'start' as const, duration: reduced ? 0 : 28 });

const destroyEmbla = (instance: ReturnType<typeof EmblaCarousel>) =>
    Effect.sync(() => {
        instance.destroy();
    });

const runCarouselAction = (api: ReturnType<typeof EmblaCarousel>, action: typeof CarouselAction.Type) => {
    CarouselAction.match(action, {
        Prev: () => api.goToPrev(),
        Next: () => api.goToNext(),
        GoTo: ({ slide, instant }) => api.goTo(slide, instant),
    });
};

const MountEmbla = Mount.makeStream('EmblaCarousel', { args: carouselMountArgs }, (viewport: HTMLDivElement, initialArgs, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const updates = yield* Effect.acquireRelease(Queue.make<CarouselSnapshot, Cause.Done>(), Queue.shutdown);
            const runtime = {
                reducedMotion: initialArgs.reducedMotion,
                slideCount: initialArgs.slideCount,
                lastActionSeq: initialArgs.actionSeq,
                syncingExternal: false,
            };
            const api = yield* Effect.acquireRelease(
                Effect.sync(() => EmblaCarousel(viewport, emblaOptions(initialArgs.reducedMotion))),
                destroyEmbla,
            );
            const emitSnapshot = (fromUser: boolean) => {
                Queue.offerUnsafe(updates, {
                    selectedSnap: api.selectedSnap(),
                    canGoToPrev: api.canGoToPrev(),
                    canGoToNext: api.canGoToNext(),
                    fromUser,
                });
            };
            const onSelect = () => emitSnapshot(!runtime.syncingExternal);
            const onReinit = () => emitSnapshot(false);
            const onPointerUp = () => {
                if (runtime.reducedMotion) {
                    api.goTo(api.selectedSnap(), true);
                }
            };
            const releaseListeners = () =>
                Effect.sync(() => {
                    api.off('select', onSelect).off('reinit', onReinit).off('pointerdown', allowDrag).off('pointerup', onPointerUp);
                });
            const applyChange = (next: typeof initialArgs) =>
                Effect.sync(() => {
                    const needsReinit = next.reducedMotion !== runtime.reducedMotion || next.slideCount !== runtime.slideCount;
                    runtime.reducedMotion = next.reducedMotion;
                    runtime.slideCount = next.slideCount;
                    if (needsReinit) {
                        api.reInit(emblaOptions(next.reducedMotion));
                    }
                    if (next.targetSlide >= 0 && next.targetSlide < next.slideCount && next.targetSlide !== api.selectedSnap()) {
                        runtime.syncingExternal = true;
                        api.goTo(next.targetSlide, true);
                        runtime.syncingExternal = false;
                    }
                    if (next.actionSeq > runtime.lastActionSeq && next.action !== null) {
                        runtime.lastActionSeq = next.actionSeq;
                        runCarouselAction(api, next.action);
                    }
                });
            yield* Effect.acquireRelease(
                Effect.sync(() => {
                    api.on('select', onSelect).on('reinit', onReinit).on('pointerdown', allowDrag).on('pointerup', onPointerUp);
                    if (initialArgs.targetSlide > 0 && initialArgs.targetSlide < initialArgs.slideCount) {
                        runtime.syncingExternal = true;
                        api.goTo(initialArgs.targetSlide, true);
                        runtime.syncingExternal = false;
                    }
                    emitSnapshot(false);
                }),
                releaseListeners,
            );
            yield* changes.pipe(Stream.runForEach(applyChange), Effect.forkScoped);
            return Stream.fromQueue(updates);
        }),
    ),
);

const initialTargetSlide = (entry: Entry, selected: Composition['id'] | undefined): number => {
    if (selected === undefined) {
        return 0;
    }
    const index = entry.compositions.findIndex(({ id }) => id === selected);
    return index === -1 ? 0 : index;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Chapter = Html.component({
    name: 'Chapter',
    props: ChapterProps,
    model: ChapterModel,
    message: ChapterMessage,
    events: ChapterEvents,
}).make({
    init: ($) => {
        const snap = initialTargetSlide($.props.entry, $.props.selected);
        return {
            selectedSnap: snap,
            canGoToPrev: snap > 0,
            canGoToNext: snap < $.props.entry.compositions.length - 1,
            near: false,
            visible: false,
            overview: 'idle' as const,
            actionSeq: 0,
            action: null,
        };
    },
    onPropsChange: (props, prev) => (props.selected === prev.selected && props.entry.compositions.length === prev.entry.compositions.length ? undefined : ChapterMessage.SyncedSelection({ target: initialTargetSlide(props.entry, props.selected) })),
    update: {
        ChangedNear: ($, { near }) => $.evolve({ near }),
        ChangedVisible: ($, { visible }) => $.evolve({ visible }),
        SyncedSelection: ($, { target }) =>
            $.evolve({
                selectedSnap: target,
                canGoToPrev: target > 0,
                canGoToNext: target < $.props.entry.compositions.length - 1,
            }),
        SyncedCarousel: ($, { snapshot }) => {
            const next = $.evolve({
                selectedSnap: snapshot.selectedSnap,
                canGoToPrev: snapshot.canGoToPrev,
                canGoToNext: snapshot.canGoToNext,
            });
            const composition = $.props.entry.compositions[snapshot.selectedSnap]?.id;
            return snapshot.fromUser && composition !== $.props.selected ? next.emit(ChapterEvents.SelectedComposition({ project: $.props.entry.id, ...(composition === undefined ? {} : { composition }) })) : next;
        },
        IssuedCarousel: ($, { action }) => $.evolve({ actionSeq: $.model.actionSeq + 1, action }),
        OpenedOverview: ($) => $.evolve({ overview: 'open' as const }),
        ClosedOverview: ($) => $.evolve({ overview: 'closed' as const }),
        PickedOverviewSlide: ($, { slide }) =>
            $.evolve({
                overview: 'closed' as const,
                actionSeq: $.model.actionSeq + 1,
                action: { _tag: 'GoTo' as const, slide, instant: $.props.reducedMotion },
            }),
    },
    view: (h, model) => {
        const { entry, selected, reducedMotion } = h.props;
        const headingId = `chapter-${entry.id}`;
        const overviewId = `overview-${entry.id}`;
        const title = Labels.entryTitle(entry);
        const details = Record.getSomes({ Role: Option.fromUndefinedOr(entry.role), Credits: Option.fromUndefinedOr(entry.credits) });
        const targetSlide = initialTargetSlide(entry, selected);
        const toolbarItems = [{ value: 'overview' }, { value: 'prev', disabled: !model.canGoToPrev }, { value: 'next', disabled: !model.canGoToNext }];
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
                                            props: { items: toolbarItems },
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
                                                            props: { disabled: !model.canGoToPrev, focusableWhenDisabled: true },
                                                            onPress: ChapterMessage.IssuedCarousel({ action: { _tag: 'Prev' } }),
                                                        })
                                                            .attr('aria-label', 'Previous composition')
                                                            .children(Icon(h, ArrowLeft, { size: 20, strokeWidth: 1.5 })),
                                                        Button(h, {
                                                            element: toolbar.button({ element: h.button.class('button', 'button-ghost').key('next'), value: 'next' }),
                                                            props: { disabled: !model.canGoToNext, focusableWhenDisabled: true },
                                                            onPress: ChapterMessage.IssuedCarousel({ action: { _tag: 'Next' } }),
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
                                  .onMount(
                                      MountEmbla({
                                          reducedMotion,
                                          slideCount: entry.compositions.length,
                                          targetSlide,
                                          actionSeq: model.actionSeq,
                                          action: model.action,
                                      }).pipe(Mount.map((snapshot) => ChapterMessage.SyncedCarousel({ snapshot }))),
                                  )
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
