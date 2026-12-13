import { SpatialNavigation } from '@rasm/web-ui/interaction/spatial-navigation';
import { OverlayDialog } from '@rasm/web-ui/overlay/dialog';
import { Option, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { CompositionGrid } from '#/media/composition-grid';
import { Labels } from '#/model/labels';
import { Portfolio } from '#/model/portfolio';

// --- [MODELS] --------------------------------------------------------------------------

const OverviewProps = Schema.Struct({
    open: Schema.Boolean,
    popupId: Schema.String,
    title: Schema.String,
    compositions: Portfolio.Composition.pipe(Schema.toType, Schema.Array),
    selected: Schema.Int,
});

const OverviewMessage = UiSchema.TaggedEnum({
    RequestedClose: {},
    PickedSlide: { slide: Schema.Int },
});

const OverviewEvents = UiSchema.TaggedEnum({
    RequestedClose: {},
    Selected: { slide: Schema.Int },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Overview = Html.component({
    name: 'Overview',
    props: OverviewProps,
    model: Schema.Null,
    message: OverviewMessage,
    events: OverviewEvents,
}).make({
    init: () => null,
    update: {
        RequestedClose: ($) => $.set($.model).emit(OverviewEvents.RequestedClose()),
        PickedSlide: ($, { slide }) => $.set($.model).emit(OverviewEvents.Selected({ slide })),
    },
    view: (h) => {
        const { props } = h;
        return OverlayDialog(h, {
            key: 'overview-dialog',
            props: { open: props.open, id: props.popupId, title: 'Contact sheet', description: props.title },
            onEmit: { RequestedClose: () => OverviewMessage.RequestedClose(), Settled: () => undefined },
            slots: {
                body: SpatialNavigation(h, {
                    key: 'overview-navigation',
                    props: { focused: props.selected },
                    onEmit: { Moved: () => undefined, Activated: ({ index }) => OverviewMessage.PickedSlide({ slide: index }) },
                    view: (navigation) =>
                        navigation
                            .grid(h.div.class('overview-list').attr('data-scroll', ''))
                            .attrs({ role: 'listbox', 'aria-label': `Compositions in ${props.title}` })
                            .children(
                                props.compositions.map((composition, slide) => {
                                    const ordinal = `Composition ${Labels.format.numeral(slide + 1, props.compositions.length)}`;
                                    const caption = Labels.compositionCaption(composition);
                                    return navigation
                                        .item(h.div.key(composition.id).class('overview-tile'), slide)
                                        .attrs({
                                            role: 'option',
                                            'aria-selected': `${slide === props.selected}`,
                                            'aria-label': Option.getOrElse(caption, () => ordinal),
                                            'data-selected': slide === props.selected ? '' : undefined,
                                            autofocus: slide === props.selected ? '' : undefined,
                                        })
                                        .on('click', OverviewMessage.PickedSlide({ slide }))
                                        .children(
                                            CompositionGrid(h, { active: false, composition, presentation: 'thumbnail', renderMedia: true }),
                                            h.div
                                                .class('overview-label', 'caption')
                                                .attr('data-stack', '2xs')
                                                .children(
                                                    h.span.class('eyebrow', 'meta').children(ordinal),
                                                    Option.match(caption, {
                                                        onNone: () => undefined,
                                                        onSome: (text) => h.span(text),
                                                    }),
                                                ),
                                        );
                                }),
                            ),
                }),
            },
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overview };
