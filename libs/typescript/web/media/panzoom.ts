import { Lucide } from '@rasm/web-ui/icons/lucide';
import { Gesture } from '@use-gesture/vanilla';
import { Effect, Number as EffectNumber, Queue, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Toolbar } from 'effect/ui/kit';
import { ArrowUpRight, Minus, Plus } from 'lucide';

// --- [MODELS] --------------------------------------------------------------------------

const PanzoomMessage = UiSchema.TaggedEnum({
    Pan: { dx: Schema.Finite, dy: Schema.Finite },
    Scale: { factor: Schema.Finite },
    Reset: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const attachGestures = (node: HTMLElement) =>
    Stream.callback<typeof PanzoomMessage.Type>((queue) =>
        Effect.acquireRelease(
            Effect.sync(() => {
                let lastScale = 1;
                return new Gesture(
                    node,
                    {
                        onDrag: ({ delta: [dx, dy], pinching }) => {
                            if (pinching !== true && (dx !== 0 || dy !== 0)) {
                                Queue.offerUnsafe(queue, PanzoomMessage.Pan({ dx, dy }));
                            }
                        },
                        onPinch: ({ first, offset: [scale] }) => {
                            if (!first && lastScale > 0 && scale > 0) {
                                Queue.offerUnsafe(queue, PanzoomMessage.Scale({ factor: scale / lastScale }));
                            }
                            lastScale = scale;
                        },
                        onWheel: ({ delta: [, dy], ctrlKey }) => {
                            if (!ctrlKey && dy !== 0) {
                                Queue.offerUnsafe(queue, PanzoomMessage.Scale({ factor: Math.exp(-dy * 0.002) }));
                            }
                        },
                    },
                    { drag: { pointer: { touch: true } }, pinch: { pointer: { touch: true }, preventDefault: true }, wheel: { preventDefault: true }, eventOptions: { passive: false } },
                );
            }),
            (gesture) => Effect.sync(() => gesture.destroy()),
        ),
    );

const MountGestures = Mount.makeStream('Panzoom', {}, attachGestures);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Panzoom = Html.component({
    name: 'Panzoom',
    props: Schema.Struct({
        href: Schema.String,
        reducedMotion: Schema.optional(Schema.Boolean),
        minScale: Schema.optional(Schema.Finite),
        maxScale: Schema.optional(Schema.Finite),
        step: Schema.optional(Schema.Finite),
        className: Schema.optional(Schema.String),
        controlsClass: Schema.optional(Schema.String),
        stageClass: Schema.optional(Schema.String),
    }),
    model: Schema.Struct({ scale: Schema.Finite, x: Schema.Finite, y: Schema.Finite }),
    message: PanzoomMessage,
    slots: ['content'] as const,
}).make({
    init: () => ({ scale: 1, x: 0, y: 0 }),
    update: {
        Pan: ($, { dx, dy }) => $.evolve({ x: $.model.x + dx, y: $.model.y + dy }),
        Scale: ($, { factor }) => $.evolve({ scale: EffectNumber.clamp($.model.scale * factor, { minimum: $.props.minScale ?? 1, maximum: $.props.maxScale ?? 4 }) }),
        Reset: ($) => $.set({ scale: 1, x: 0, y: 0 }),
    },
    view: (h, model) => {
        const { props } = h;
        const factor = Math.exp(props.step ?? 0.3);
        const stageStyle = { touchAction: 'none', transform: `translate3d(${model.x}px, ${model.y}px, 0) scale(${model.scale})`, ...(props.reducedMotion === true ? {} : { transition: 'transform 120ms ease-out' }) };
        return h.div.class(props.className).children(
            h.div.class(props.controlsClass).children(
                Toolbar(h, {
                    key: 'panzoom-toolbar',
                    props: { items: [{ value: 'zoom-out' }, { value: 'fit' }, { value: 'zoom-in' }] },
                    view: (tb) =>
                        tb
                            .root(h.div)
                            .attr('aria-label', 'Zoom')
                            .children(
                                Button(h, { element: tb.button({ element: h.button.key('zoom-out'), value: 'zoom-out' }), onPress: PanzoomMessage.Scale({ factor: 1 / factor }) })
                                    .attr('aria-label', 'Zoom out')
                                    .children(Lucide(h, Minus, { size: 16 })),
                                Button(h, { element: tb.button({ element: h.button.key('fit'), value: 'fit' }), onPress: PanzoomMessage.Reset() }).children('Fit'),
                                Button(h, { element: tb.button({ element: h.button.key('zoom-in'), value: 'zoom-in' }), onPress: PanzoomMessage.Scale({ factor }) })
                                    .attr('aria-label', 'Zoom in')
                                    .children(Lucide(h, Plus, { size: 16 })),
                            ),
                }),
                h.a.attrs({ href: props.href, rel: 'noreferrer', target: '_blank' }).children('Original', Lucide(h, ArrowUpRight, { size: 16 })),
            ),
            h.div.class(props.stageClass).children(h.div.style(stageStyle).onMount(MountGestures({})).children(h.slots.content)),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Panzoom };
