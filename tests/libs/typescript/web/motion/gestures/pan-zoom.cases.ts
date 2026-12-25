import { PanZoom } from '@rasm/web-motion/gestures/pan-zoom';
import { Option, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Placement = Schema.Struct({ x: Schema.Finite, y: Schema.Finite, scale: Schema.Finite, angle: Schema.Finite });

const Message = UiSchema.TaggedEnum({ Reported: { event: PanZoom.Event } });

// --- [FIXTURES] ------------------------------------------------------------------------

const moved = ({ x, y, scale, angle }: typeof Placement.Type, { origin, factor, delta, angle: turned }: typeof PanZoom.Change.Type) => {
    const cosine = factor * Math.cos(turned);
    const sine = factor * Math.sin(turned);
    return { scale: scale * factor, angle: angle + turned, x: origin.x + delta.x + cosine * (x - origin.x) - sine * (y - origin.y), y: origin.y + delta.y + sine * (x - origin.x) + cosine * (y - origin.y) };
};

const Sheet = Html.component({ name: 'Sheet', props: PanZoom.Options, model: Schema.Struct({ placed: Placement, change: Schema.Option(PanZoom.Change), committed: Schema.Int }), message: Message }).make({
    init: () => ({ placed: { x: 0, y: 0, scale: 1, angle: 0 }, change: Option.none(), committed: 0 }),
    update: {
        Reported: ($, { event }) =>
            PanZoom.Event.match(event, { Previewed: ({ change }) => $.evolve({ change: Option.some(change) }), Cancelled: () => $.evolve({ change: Option.none() }), Committed: ({ change }) => $.set({ change: Option.none(), placed: moved($.model.placed, change), committed: $.model.committed + 1 }) }),
    },
    view: (h, { placed, change, committed }) => {
        const { x, y, scale, angle } = Option.match(change, { onNone: () => placed, onSome: (pending) => moved(placed, pending) });
        return h.div.children(
            h.div
                .attrs({ role: 'application', 'aria-label': 'Sheet' })
                .style({ inlineSize: '400px', blockSize: '300px', overflow: 'clip', background: 'var(--color-panel)' })
                .onMount(PanZoom(h.props).pipe(Mount.map((event) => Message.Reported({ event }))))
                .children(
                    h.div
                        .attrs({ role: 'img', 'aria-label': 'Drawing' })
                        .style({
                            inlineSize: '400px',
                            blockSize: '300px',
                            background: 'conic-gradient(var(--color-separator-strong) 25%, transparent 0 50%, var(--color-separator-strong) 0 75%, transparent 0) 0 0 / 40px 40px',
                            transformOrigin: '0 0',
                            transform: `translate(${x}px, ${y}px) rotate(${angle}rad) scale(${scale})`,
                        }),
                ),
            h.output(`${committed}`),
        );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PanZoomCases = Case.make(Sheet, { moving: { props: {} }, zooming: { props: { pan: false, wheel: 2 } }, turning: { props: { rotate: true } }, scrolling: { props: { scroll: { x: { minimum: 0, maximum: 0 }, y: { maximum: 0 } } } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PanZoomCases };
