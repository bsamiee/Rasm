import '@rasm/web-effects/styles/effects.css';
import { Connector } from '@rasm/web-effects/connector';
import { Paint } from '@rasm/web-effects/paint';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Point = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const Pair = Html.component({ name: 'Connector', props: Schema.Struct({ link: Connector, from: Point, to: Point }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const node = (name: string, { x, y }: typeof Point.Type) =>
            h.a
                .attr('href', `#${name}`)
                .style({ position: 'absolute', top: `${y}px`, left: `${x}px`, inlineSize: '40px', blockSize: '40px', textAlign: 'center', lineHeight: '40px', background: 'var(--color-canvas)', color: 'var(--color-neutral-text)', anchorName: `--${name}` })
                .children(name);
        return h.section.style({ blockSize: '16rem' }).children(node('a', h.props.from), node('b', h.props.to), ...Connector.view(h, h.props.link));
    },
});

const beam = [
    Paint.Linear({
        angle: 90,
        stops: [
            { color: 'accent-fill', alpha: 0, at: { follows: 'phase', from: -0.4, to: 0.8 } },
            { color: 'accent-fill', at: { follows: 'phase', from: -0.2, to: 1 } },
            { color: 'accent-fill', alpha: 0, at: { follows: 'phase', from: 0, to: 1.2 } },
        ],
    }),
    Paint.Solid({ color: 'separator-strong' }),
] as const;
const light = Paint.Linear({ angle: 90, stops: [{ color: 'accent-fill', alpha: 0 }, { color: 'accent-fill' }] });
const ends = { from: { anchor: '--a' }, to: { anchor: '--b' } } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const ConnectorCases = Case.make(Pair, {
    straight: { props: { link: Connector.make({ ...ends, paint: [Paint.Solid({ color: 'accent-fill' })] }), from: { x: 20, y: 20 }, to: { x: 240, y: 180 } } },
    rising: { props: { link: Connector.make({ ...ends, bend: 1, paint: beam, phase: 'infinite' }), from: { x: 20, y: 180 }, to: { x: 240, y: 20 } } },
    downward: { props: { link: Connector.make({ from: { anchor: '--a', y: 1 }, to: { anchor: '--b', y: 0 }, axis: 'y', bend: 1, width: 3, paint: beam, phase: 'infinite' }), from: { x: 60, y: 10 }, to: { x: 200, y: 190 } } },
    lightAlongCurve: {
        props: {
            link: Connector.make({ ...ends, bend: 1, width: 3, paint: [light], along: { size: 60, at: { follows: 'phase', from: -0.2, to: 1.2 } }, glow: { blur: 4, opacity: 0.6 }, phase: 'infinite' }),
            from: { x: 20, y: 20 },
            to: { x: 240, y: 180 },
        },
    },
    drawnDashes: { props: { link: Connector.make({ ...ends, bend: 1, dashes: [6, 5], paint: [Paint.Solid({ color: 'separator-strong' })], drawn: { follows: 'phase', from: 0, to: 1, curve: 'smooth' }, phase: 'alternate' }), from: { x: 240, y: 180 }, to: { x: 20, y: 20 } } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ConnectorCases };
