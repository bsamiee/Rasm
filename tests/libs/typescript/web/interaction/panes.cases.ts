import { Panes } from '@rasm/web-interaction/panes';
import { Move } from '@rasm/web-interaction/pointer/move';
import { Array, Option, Schema, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { ListNavigation } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Dragged: { event: Move.Event }, Pressed: { delta: Schema.Finite } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Workspace = Html.component({ name: 'Workspace', props: Schema.Struct({ layout: Panes, extent: Schema.Finite }), model: Schema.Struct({ layout: Panes, from: Schema.Option(Panes) }), message: Message }).make({
    init: ($) => ({ layout: $.props.layout, from: Option.none() }),
    update: ($, message) => {
        const from = Option.getOrElse($.model.from, () => $.model.layout);
        return Message.match(message, {
            Pressed: ({ delta }) => $.evolve({ layout: $.model.layout.step(0, delta) }),
            Dragged: ({ event }) =>
                Move.Event.matchOrElse(event, { Started: () => $.evolve({ from: Option.some($.model.layout) }), Moved: ({ offset }) => $.evolve({ layout: from.resize(0, (offset.inline / $.props.extent) * 100) }), Cancelled: () => $.set({ layout: from, from: Option.none() }) }, () => $.evolve({ from: Option.none() })),
        });
    },
    view: (h, { layout }) => {
        const { sizes } = layout;
        const { minimum, maximum } = layout.limits(0);
        const { next, previous } = ListNavigation.arrowKeys('horizontal');
        const by: Readonly<Record<string, number>> = { [next]: 1, [previous]: -1, Home: -Infinity, End: Infinity };
        return h.div.children(
            h.div.style({ display: 'flex', inlineSize: `${h.props.extent}px`, blockSize: '120px' }).children(
                h.section
                    .attr('aria-label', 'Layers')
                    .style({ inlineSize: `${sizes[0]}%`, overflow: 'hidden' })
                    .children('Layers'),
                h.div
                    .attrs({ role: 'separator', tabindex: '0', 'aria-orientation': 'vertical', 'aria-label': 'Layers width', 'aria-valuenow': `${sizes[0]}`, 'aria-valuemin': `${minimum}`, 'aria-valuemax': `${maximum}` })
                    .style({ inlineSize: '10px', cursor: 'col-resize', background: 'gray' })
                    .on('keydown', ({ key }) => UndefinedOr.map(by[key], (delta) => Message.Pressed({ delta })), { preventDefault: true })
                    .onMount(Move({ axis: 'inline' }).pipe(Mount.map((event) => Message.Dragged({ event })))),
                h.section.attr('aria-label', 'Canvas').style({ flex: '1' }).children('Canvas'),
            ),
            h.output.attr('aria-label', 'Reports').children(Array.map(sizes, Math.round).join(' ')),
        );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PanesCases = Case.make(Workspace, {
    collapsible: {
        props: {
            layout: Panes.make({
                panes: [
                    { minimum: 20, maximum: 60, collapsedSize: 0 },
                    { minimum: 30, maximum: 100 },
                ],
                sizes: [30, 70],
            }),
            extent: 400,
        },
    },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PanesCases };
