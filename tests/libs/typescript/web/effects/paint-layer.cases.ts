import '@rasm/web-effects/styles/effects.css';
import { Paint } from '@rasm/web-effects/paint';
import { PaintLayer } from '@rasm/web-effects/paint-layer';
import { Pattern } from '@rasm/web-effects/pattern';
import { SvgFilter } from '@rasm/web-effects/svg-filter';
import { PointerPosition } from '@rasm/web-motion/gestures/pointer-position';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Surface = Html.component({ name: 'PaintLayer', props: Schema.Struct({ layers: Schema.Array(PaintLayer), text: Schema.String, radius: Schema.Finite }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.section
            .style({ display: 'grid', placeItems: 'center', blockSize: '16rem', borderRadius: `${h.props.radius}px`, color: 'var(--color-neutral-text)' })
            .onMount(PointerPosition())
            .children(h.a.attr('href', '#read').children(h.props.text), ...h.props.layers.map((layer) => PaintLayer.view(h, layer))),
});

const grain = SvgFilter.make({ input: { _tag: 'Turbulence', frequency: { x: 0.8, y: 0.8 }, octaves: 3 }, alpha: { gain: 3, bias: -1.2 } });
const grid = Pattern.make({ cell: { width: 28, height: 28 }, mark: { _tag: 'Path', data: 'M-14 -14H14M-14 -14V14' }, stroke: { width: 1 } });

const pointer = { x: { follows: 'pointer-x', from: 0, to: 1 }, y: { follows: 'pointer-y', from: 0, to: 1 } } as const;

const props = { text: 'Harbour Library', radius: 24 };

// --- [COMPOSITION] ---------------------------------------------------------------------

const PaintLayerCases = Case.make(Surface, {
    solid: { props: { ...props, layers: [PaintLayer.make({ paint: [Paint.Solid({ color: 'accent-tint' })] })] } },
    turningBorder: {
        props: {
            ...props,
            layers: [
                PaintLayer.make({
                    paint: [Paint.Conic({ center: { x: 0.5, y: 0.5 }, angle: { follows: 'phase', from: 0, to: 360 }, stops: [{ color: 'accent-fill' }, { color: 'success-fill' }, { color: 'warning-fill' }, { color: 'accent-fill' }] })],
                    area: PaintLayer.Area.Border({ width: 3 }),
                    glow: { blur: 12, saturation: 1.6, opacity: 0.8 },
                    phase: 'infinite',
                }),
            ],
        },
    },
    lightAlongBorder: {
        props: {
            ...props,
            layers: [
                PaintLayer.make({
                    paint: [Paint.Radial({ center: { x: 0.5, y: 0.5 }, radius: { x: 0.5, y: 0.5 }, stops: [{ color: 'accent-fill' }, { color: 'accent-fill', alpha: 0 }] })],
                    area: PaintLayer.Area.Border({ width: 3, beam: { size: 90, position: { follows: 'phase', from: 0, to: 1 } } }),
                    phase: 'infinite',
                }),
            ],
        },
    },
    pointerLight: {
        props: {
            ...props,
            layers: [
                PaintLayer.make({
                    paint: [
                        Paint.Radial({
                            center: pointer,
                            radius: { pixels: 180 },
                            stops: [
                                { color: 'accent-fill', alpha: 0.5 },
                                { color: 'accent-fill', alpha: 0 },
                            ],
                        }),
                    ],
                }),
            ],
        },
    },
    fadedGrid: { props: { ...props, layers: [PaintLayer.make({ paint: [Paint.Solid({ color: 'neutral-text', alpha: 0.4 })], mask: [grid, Paint.Radial({ center: { x: 0.5, y: 0.5 }, radius: { x: 0.6, y: 0.7 }, stops: [{ color: 'neutral-text' }, { color: 'neutral-text', alpha: 0 }] })] })] } },
    gridUnderPointer: { props: { ...props, layers: [PaintLayer.make({ paint: [Paint.Solid({ color: 'accent-fill' })], mask: [grid, Paint.Radial({ center: pointer, radius: { pixels: 140 }, stops: [{ color: 'neutral-text' }, { color: 'neutral-text', alpha: 0 }] })] })] } },
    grain: { props: { ...props, layers: [PaintLayer.make({ paint: [Paint.Solid({ color: 'accent-tint' })] }), PaintLayer.make({ paint: [Paint.Solid({ color: 'neutral-text', alpha: 0.35 })], mask: [grain] })] } },
    softeningEdge: {
        props: {
            ...props,
            layers: [
                PaintLayer.make({
                    paint: [
                        Paint.Linear({
                            angle: 90,
                            repeat: true,
                            stops: [
                                { color: 'neutral-text', position: 0 },
                                { color: 'neutral-text', position: 0.02 },
                                { color: 'canvas', position: 0.02 },
                                { color: 'canvas', position: 0.04 },
                            ],
                        }),
                    ],
                }),
                PaintLayer.make({ backdrop: { blur: 24, toward: 180 }, stack: 'over' }),
            ],
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PaintLayerCases };
