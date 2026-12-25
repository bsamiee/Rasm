import '@rasm/web-effects/styles/effects.css';
import { Paint } from '@rasm/web-effects/paint';
import { PaintLayer } from '@rasm/web-effects/paint-layer';
import { Pattern } from '@rasm/web-effects/pattern';
import { Scatter } from '@rasm/web-effects/scatter';
import { PointerPosition } from '@rasm/web-motion/gestures/pointer-position';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Field = Html.component({ name: 'Scatter', props: Schema.Struct({ marks: Scatter, paint: Paint, ratio: Schema.Finite, radius: Schema.Finite, mask: Schema.Array(Pattern) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { marks, paint, ratio, radius, mask } = h.props;
        return h.section
            .style({ display: 'grid', placeItems: 'center', blockSize: '16rem', color: 'var(--color-neutral-text)' })
            .onMount(PointerPosition())
            .children(
                h.a.attr('href', '#read').children('Harbour Library'),
                Scatter.view(h, marks, () => h.i.style({ aspectRatio: `${ratio}`, borderRadius: `${radius}px`, ...PaintLayer.style({ paint: [paint], mask }) })),
            );
    },
});

const dot = { paint: Paint.Solid({ color: 'accent-fill' }), ratio: 1, radius: 20, mask: [] };
const star = Pattern.make({ cell: { width: 24, height: 24 }, mark: { _tag: 'Star', points: 4, radius: 11, innerRatio: 0.3 } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ScatterCases = Case.make(Field, {
    fallingStreaks: {
        props: {
            marks: Scatter.make({ count: 14, x: { least: 0, most: 1.4 }, y: -0.05, size: 60, heading: 145, rotation: 145, travel: { least: 180, most: 420 }, offset: { least: 0, most: 1 }, cycles: { least: 1, most: 3, step: 1 }, fadeOut: 0.3, phase: 'infinite' }),
            paint: Paint.Linear({ angle: 90, stops: [{ color: 'accent-fill' }, { color: 'accent-fill', alpha: 0 }] }),
            ratio: 30,
            radius: 1,
            mask: [],
        },
    },
    orbit: { props: { ...dot, marks: Scatter.make({ count: 8, size: 16, heading: { first: 0, last: 360 }, radius: 90, sweep: 360, phase: 'infinite' }) } },
    burst: { props: { ...dot, radius: 0, marks: Scatter.make({ count: 60, y: 0.9, size: { least: 5, most: 10 }, heading: { least: -130, most: -50 }, travel: { least: 1200, most: 3600 }, drag: 6, gravity: 900, spin: { least: -360, most: 360 }, tumble: { least: 570, most: 1260 }, fadeOut: 0.6, phase: 'once' }) } },
    glints: { props: { ...dot, mask: [star], radius: 0, marks: Scatter.make({ count: 12, x: { least: 0, most: 1 }, y: { least: 0, most: 1 }, size: 24, shrink: { least: 0, most: 0.6 }, offset: { least: 0, most: 1 }, hop: 0.618, sway: 30, fadeIn: 0.4, fadeOut: 0.4, phase: 'infinite' }) } },
    towardPointer: { props: { ...dot, marks: Scatter.make({ count: 40, x: { least: 0, most: 1 }, y: { least: 0, most: 1 }, size: { least: 3, most: 8 }, pull: { least: 1, most: 40 } }) } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScatterCases };
