import { Carousel } from '@rasm/web-ui/collections/carousel';
import { Icon } from '@rasm/web-ui/display/icon';
import { Array, Option, Predicate, Record, Schema, String } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlMount } from 'effect/ui/html';
import { DialogTrigger } from 'effect/ui/kit';
import { Grid2x2 } from 'lucide';
import { CompositionGrid } from '#/media/composition-grid';
import { PlacementFigure } from '#/media/placement-figure';
import { MediaStatus } from '#/media/status';
import { Portfolio } from '#/model/portfolio';
import { SiteRoute } from '#/site/route';

// --- [TYPES] ---------------------------------------------------------------------------

const entrySchema: Schema.Codec<typeof Portfolio.Entry.Type> = Schema.toType(Portfolio.Entry);

const EntrySectionProps = Schema.Struct({ entry: entrySchema, selected: Schema.optional(Portfolio.Composition.fields.id), overview: Schema.Literals(['idle', 'open', 'closed']), slot: Schema.optional(Schema.Int) });

const EntrySectionModel = Schema.Struct({ near: Schema.Boolean, visible: Schema.Boolean, attempt: Schema.Int });

const EntrySectionMessage = UiSchema.TaggedEnum({ ChangedNear: { near: Schema.Boolean }, ChangedVisible: { visible: Schema.Boolean }, MovedSlide: { slide: Schema.Int }, PressedOverview: {}, RequestedClose: {}, PickedSlide: { slide: Schema.Int }, PressedPicture: { slot: Schema.Int }, ClickedRetry: {} });

const EntrySectionEvents = UiSchema.TaggedEnum({
    SelectedComposition: { project: Portfolio.Entry.fields.id, composition: Schema.optional(Portfolio.Composition.fields.id) },
    OpenedContactSheet: { project: Portfolio.Entry.fields.id, composition: Schema.optional(Portfolio.Composition.fields.id) },
    OpenedPicture: { project: Portfolio.Entry.fields.id, composition: Schema.optional(Portfolio.Composition.fields.id), slot: Schema.Int },
    ClosedLayer: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const LazyContactSheet = Component.lazy('ContactSheet', () => import('#/site/contact-sheet').then((module) => module.ContactSheet));

const findSlide = ({ entry, selected }: typeof EntrySectionProps.Type) => Array.findFirstIndex(entry.compositions, ({ id }) => id === selected).pipe(Option.getOrElse(() => 0));

const slideAt = ({ entry }: typeof EntrySectionProps.Type, slide: number) => ({ project: entry.id, composition: entry.compositions[slide]?.id });

// --- [COMPOSITION] ---------------------------------------------------------------------

const EntrySection = Html.component({ name: 'EntrySection', props: EntrySectionProps, model: EntrySectionModel, message: EntrySectionMessage, events: EntrySectionEvents }).make({
    init: () => ({ near: false, visible: false, attempt: 0 }),
    update: {
        ChangedNear: ($, { near }) => $.evolve({ near }),
        ChangedVisible: ($, { visible }) => $.evolve({ visible }),
        MovedSlide: ($, { slide }) => $.emit(...(slide === findSlide($.props) ? [] : [EntrySectionEvents.SelectedComposition(slideAt($.props, slide))])),
        PressedOverview: ($) => $.emit(EntrySectionEvents.OpenedContactSheet(slideAt($.props, findSlide($.props)))),
        PressedPicture: ($, { slot }) => $.emit(EntrySectionEvents.OpenedPicture({ ...slideAt($.props, findSlide($.props)), slot })),
        RequestedClose: ($) => $.emit(EntrySectionEvents.ClosedLayer()),
        PickedSlide: ($, { slide }) => $.emit(slide === findSlide($.props) ? EntrySectionEvents.ClosedLayer() : EntrySectionEvents.SelectedComposition(slideAt($.props, slide))),
        ClickedRetry: ($) => $.evolve({ attempt: $.model.attempt + 1 }),
    },
    view: (h, model) => {
        const { entry, overview, slot: viewed } = h.props;
        const selected = findSlide(h.props);
        const headingId = SiteRoute.heading(entry);
        const contactSheetId = `contact-sheet-${entry.id}`;
        const title = Portfolio.Entry.label(entry);
        const details = Record.getSomes({ Role: Option.fromUndefinedOr(entry.role), Credits: Option.fromUndefinedOr(entry.credits) });
        const meta = [entry.year, entry.location].filter(Predicate.isNotUndefined).join(' / ');
        return h.section
            .class('entry-section')
            .attrs({ id: SiteRoute.anchor(entry), 'aria-labelledby': headingId })
            .onMount(HtmlMount.OnScreen({ rootMargin: '100% 0px' }).pipe(Mount.map((near) => EntrySectionMessage.ChangedNear({ near }))))
            .children(
                h.div.class('entry-heading').children(
                    h.div
                        .class('entry-meta', 'eyebrow', 'meta')
                        .attr('data-stack', '2xs')
                        .children(h.span.class('ordinal').children(String.capitalize(entry.kind)), String.isNonEmpty(meta) ? h.span(meta) : undefined),
                    h.h3.class('entry-title').attrs({ id: headingId, tabindex: '-1' }).children(title),
                    entry.cover === undefined ? undefined : h.div.class('entry-cover').children(PlacementFigure(h, { key: `cover-${entry.cover.asset.id}`, props: { active: false, placement: entry.cover, presentation: 'thumbnail', priority: false, renderMedia: true } })),
                    entry.description === undefined ? undefined : h.p.class('entry-lead', 'lead').children(entry.description),
                ),
                Array.match(entry.compositions, {
                    onEmpty: () => h.h4.class('entry-empty').children('No compositions yet'),
                    onNonEmpty: (compositions) =>
                        h.div
                            .class('entry-compositions')
                            .onMount(HtmlMount.OnScreen({}).pipe(Mount.map((visible) => EntrySectionMessage.ChangedVisible({ visible }))))
                            .children(
                                Carousel(h, {
                                    label: `${title} compositions`,
                                    slides: Array.map(compositions, (composition, slide) => ({
                                        id: composition.id,
                                        children: CompositionGrid(h, {
                                            active: model.visible && slide === selected,
                                            composition,
                                            presentation: 'expandable',
                                            renderMedia: model.near && Math.abs(slide - selected) <= 1,
                                            viewer: { open: slide === selected ? viewed : undefined, onOpen: (slot) => EntrySectionMessage.PressedPicture({ slot }), onClose: EntrySectionMessage.RequestedClose() },
                                        }),
                                    })),
                                    current: compositions[selected]?.id,
                                    onCurrent: (id) => EntrySectionMessage.MovedSlide({ slide: compositions.findIndex((composition) => composition.id === id) }),
                                    leading:
                                        compositions.length === 1
                                            ? undefined
                                            : DialogTrigger(h, { element: h.button.class('contact-sheet-trigger').key('contact-sheet'), props: { open: overview === 'open', popupId: contactSheetId }, onPress: EntrySectionMessage.PressedOverview() }).children(Icon(h, Grid2x2), 'Overview'),
                                }),
                                overview === 'idle'
                                    ? undefined
                                    : LazyContactSheet(h, {
                                          key: `contact-sheet-${model.attempt}`,
                                          props: { open: overview === 'open', popupId: contactSheetId, title, compositions, selected },
                                          onEmit: { RequestedClose: () => EntrySectionMessage.RequestedClose(), Selected: ({ slide }) => EntrySectionMessage.PickedSlide({ slide }) },
                                          fallback: (result) =>
                                              result._tag === 'Failure'
                                                  ? h.div.attrs({ role: 'alert', 'data-row': '', hidden: overview === 'open' ? undefined : '' }).children(h.span('Contact sheet failed to load'), MediaStatus.retry(h, { attempt: model.attempt, onRetry: EntrySectionMessage.ClickedRetry() }))
                                                  : h.output.attr('data-visually-hidden', '').children('Opening contact sheet…'),
                                      }),
                            ),
                }),
                Record.isEmptyReadonlyRecord(details)
                    ? undefined
                    : h.dl
                          .class('entry-details', 'caption')
                          .attr('data-row', '')
                          .children(Record.collect(details, (label, value) => h.div.key(label).children(h.dt.class('eyebrow', 'meta').children(label), h.dd(value)))),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { EntrySection };
