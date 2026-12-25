import { Move } from '@rasm/web-interaction/pointer/move';
import { Number, Option, Record, Schema, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Slider } from 'effect/ui/kit';
import { PlacementMedia } from '#/media/placement-media';
import { Asset } from '#/model/asset';
import { Placement } from '#/model/placement';

// --- [TYPES] ---------------------------------------------------------------------------

const Point = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const Message = UiSchema.TaggedEnum({ Dragged: { event: Move.Event }, Slid: { point: Point } });

const Events = UiSchema.TaggedEnum({ Moved: Point.fields });

// --- [COMPOSITION] ---------------------------------------------------------------------

const FocalPoint = Html.component({ name: 'FocalPoint', props: Schema.Struct({ asset: Schema.toType(Asset.cases.image), ...Point.fields }), model: Schema.Struct({ from: Schema.Option(Point) }), message: Message, events: Events }).make({
    init: () => ({ from: Option.none() }),
    update: {
        Dragged: ($, { event }) => {
            const place = ({ fraction }: Pick<typeof Move.Event.cases.Moved.Type, 'fraction'>) => Events.Moved({ x: Number.round(fraction.inline * Placement.focalPointRange.maximum, 0), y: Number.round(fraction.block * Placement.focalPointRange.maximum, 0) });
            return Move.Event.matchOrElse(
                event,
                {
                    Started: (started) => $.evolve({ from: Option.some(Struct.pick($.props, ['x', 'y'])) }).emit(place(started)),
                    Moved: (moved) => $.emit(place(moved)),
                    Ended: () => $.evolve({ from: Option.none() }),
                    Cancelled: () => $.evolve({ from: Option.none() }).emit(...Option.toArray(Option.map($.model.from, Events.Moved))),
                },
                () => $.model,
            );
        },
        Slid: ($, { point }) => $.emit(Events.Moved(point)),
    },
    view: (h) => {
        const { asset, x, y } = h.props;
        return h.div.attr('data-stack', 'xs').children(
            h.div
                .class('focal-picture')
                .attr('dir', 'ltr')
                .style({ '--focal-x': `${x}%`, '--focal-y': `${y}%`, '--media-ratio': `${asset.width / asset.height}` })
                .onMount(Move({ threshold: 0 }).pipe(Mount.map((event) => Message.Dragged({ event }))))
                .children(PlacementMedia(h, { key: 'picture', props: { active: true, placement: { kind: 'image', asset, role: 'drawing' }, presentation: 'preview' } }), h.span.class('focal-marker')),
            h.div
                .class('field-pair')
                .children(
                    Record.collect({ x: 'Horizontal', y: 'Vertical' } as const, (axis, direction) =>
                        Slider(h, {
                            key: axis,
                            props: { value: h.props[axis], min: Placement.focalPointRange.minimum, max: Placement.focalPointRange.maximum },
                            onEmit: ({ value }) => (typeof value === 'number' ? Message.Slid({ point: { x, y, [axis]: value } }) : undefined),
                            view: (slider) =>
                                slider
                                    .root(h.div.class('slider'))
                                    .children(
                                        h.span.attr('data-field-label', '').children(`${direction} focal point`),
                                        slider.value(h.output).children(`${h.props[axis]}`),
                                        slider.control(slider.track(h.div.class('slider-track'))).children(slider.thumb({ element: h.div.class('slider-thumb'), input: h.input.attr('aria-label', `${direction} focal point`) })),
                                    ),
                        }),
                    ),
                ),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocalPoint };
