import { PanZoom } from '@rasm/web-motion/gestures/pan-zoom';
import { Option, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const PLAN = `data:image/svg+xml,${encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="400" height="300"><path d="M0 0H200V150H0ZM200 150H400V300H200Z" fill="gray"/></svg>')}`;

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reported: { event: PanZoom.Event } });
const Placement = Schema.Struct({ x: Schema.Finite, y: Schema.Finite, scale: Schema.Finite, angle: Schema.Finite });

// --- [FIXTURES] ------------------------------------------------------------------------

const Sheet = Html.component({ name: 'Sheet', props: PanZoom.Args, model: Schema.Struct({ placed: Placement, change: Schema.Option(PanZoom.Change), committed: Schema.Int, tapped: Schema.Int }), message: Message }).make({
    init: () => ({ placed: { x: 0, y: 0, scale: 1, angle: 0 }, change: Option.none(), committed: 0, tapped: 0 }),
    update: {
        Reported: ($, { event }) =>
            PanZoom.Event.match(event, {
                Tapped: ({ count }) => $.evolve({ tapped: count }),
                Previewed: ({ change }) => $.evolve({ change: Option.some(change) }),
                Cancelled: () => $.evolve({ change: Option.none() }),
                Committed: ({ change }) => $.evolve({ change: Option.none(), placed: PanZoom.apply(change, $.model.placed), committed: $.model.committed + 1 }),
            }),
    },
    view: (h, { placed, change, committed, tapped }) => {
        const { x, y, scale, angle } = Option.match(change, { onNone: () => placed, onSome: (pending) => PanZoom.apply(pending, placed) });
        return h.div.children(
            h.div
                .attrs({ role: 'application', 'aria-label': 'Sheet' })
                .style({ inlineSize: '400px', blockSize: '300px', overflow: 'clip', background: 'var(--color-panel)' })
                .onMount(PanZoom(h.props).pipe(Mount.map((event) => Message.Reported({ event }))))
                .children(h.img.attrs({ src: PLAN, alt: 'Drawing' }).style({ display: 'block', inlineSize: '400px', blockSize: '300px', transformOrigin: '0 0', transform: `translate(${x}px, ${y}px) rotate(${angle}rad) scale(${scale})` })),
            h.output(`${committed}`),
            h.p.attrs({ role: 'note' }).children(`${tapped}`),
        );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PanZoomCases = Case.make(Sheet, {
    moving: { props: {} },
    zooming: { props: { pan: false, wheelSpeed: 2 } },
    turning: { props: { rotate: true } },
    coasting: { props: { momentum: {} } },
    mouse: { props: PanZoom.Args.make({ pointerTypes: ['mouse'] }) },
    scrolling: { props: { scroll: { x: { minimum: 0, maximum: 0 }, y: { maximum: 0 } } } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PanZoomCases };
