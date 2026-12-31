import { Move } from '@rasm/web-interaction/pointer/move';
import { Duration, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reported: { event: Move.Event }, Clicked: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const describe = Move.Event.match({
    Hovered: ({ local }) => `over ${Math.round(local.x)},${Math.round(local.y)}`,
    Exited: () => 'left',
    Started: ({ local }) => `from ${Math.round(local.x)},${Math.round(local.y)}`,
    Moved: ({ offset }) => `by ${Math.round(offset.inline)},${Math.round(offset.block)}`,
    Ended: ({ offset }) => `to ${Math.round(offset.inline)},${Math.round(offset.block)}`,
    Cancelled: ({ reason }) => reason,
});

// --- [FIXTURES] ------------------------------------------------------------------------

const SheetBoard = Html.component({
    name: 'SheetBoard',
    props: Schema.Struct({ ...Move.Args.fields, dir: Schema.optional(Schema.Literals(['ltr', 'rtl'])), reach: Schema.optional(Schema.Finite) }),
    model: Schema.Struct({ log: Schema.Array(Schema.String), speed: Schema.String, clicks: Schema.Int, locked: Schema.Boolean }),
    message: Message,
}).make({
    init: () => ({ log: [], speed: '', clicks: 0, locked: false }),
    update: {
        Reported: ($, { event }) => $.evolve({ log: [...$.model.log, describe(event)], speed: Move.Event.guards.Ended(event) ? `${Math.round(event.velocity.inline)},${Math.round(event.velocity.block)}` : $.model.speed, locked: Move.Event.guards.Moved(event) && event.offset.inline > ($.props.reach ?? Infinity) }),
        Clicked: ($) => $.evolve({ clicks: (count) => count + 1 }),
    },
    view: (h, { log, speed, clicks, locked }) => {
        const { dir = 'ltr', reach: _, disabled = locked, ...args } = h.props;
        return h.div
            .attr('dir', dir)
            .style({ padding: '40px', minBlockSize: '1800px' })
            .children(
                h.div
                    .attr('data-testid', 'board')
                    .style({ inlineSize: '400px', blockSize: '200px', outline: '1px solid' })
                    .onMount(Move({ ...args, disabled }).pipe(Mount.map((event) => Message.Reported({ event }))))
                    .on('click', Message.Clicked())
                    .children(h.button.attr('type', 'button').children('Rotate sheet')),
                h.output.attr('aria-label', 'Reports').children(log.join(' | ')),
                h.output.attr('aria-label', 'Speed').children(speed),
                h.output.attr('aria-label', 'Clicks').children(`${clicks}`),
            );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const MoveCases = Case.make(SheetBoard, {
    press: { props: { threshold: 0 } },
    defaults: { props: {} },
    threshold: { props: { threshold: 5, ignore: 'button' } },
    inline: { props: { axis: 'inline', threshold: 5 } },
    touchInline: { props: { axis: { touch: 'inline' }, threshold: 5 } },
    dominant: { props: { axis: 'dominant', threshold: 5 } },
    mirrored: { props: { dir: 'rtl', velocityWindow: Duration.minutes(1) } },
    rested: { props: { velocityWindow: Duration.millis(40) } },
    hover: { props: { hover: true, threshold: 5 } },
    gripped: { props: { hold: Duration.seconds(10), grip: 'button' } },
    held: { props: { hold: Duration.millis(200), threshold: 5 } },
    disabled: { props: { disabled: true } },
    reach: { props: { reach: 60 } },
    middle: { props: { button: 1 } },
    right: { props: { button: 2, threshold: 5 } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MoveCases };
