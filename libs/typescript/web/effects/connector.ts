import { Array, Effect, Schema } from 'effect';
import type { Html } from 'effect/ui/html';
import { Decoration } from '#/decoration';
import { Paint } from '#/paint';
import { Quantity } from '#/quantity';
import { svgImage } from '#/svg-image';

// --- [VALUES] --------------------------------------------------------------------------

const LEAST = 1 / 128;

// --- [TYPES] ---------------------------------------------------------------------------

const End = Schema.Struct({
    anchor: Schema.TemplateLiteral(['--', Schema.String]),
    x: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0.5))),
    y: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0.5))),
    offset: Schema.Struct({ x: Schema.Finite, y: Schema.Finite }).pipe(Schema.withConstructorDefault(Effect.succeed({ x: 0, y: 0 }))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

class Connector extends Schema.Opaque<Connector>()(
    Schema.Struct({
        ...Decoration.fields,
        from: End,
        to: End,
        axis: Schema.Literals(['x', 'y']).pipe(Schema.withConstructorDefault(Effect.succeed('x'))),
        bend: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
        width: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(2))),
        dashes: Schema.optionalKey(Schema.NonEmptyArray(Schema.Finite)),
        paint: Schema.NonEmptyArray(Paint),
        drawn: Quantity.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
        along: Schema.optionalKey(Schema.Struct({ size: Schema.Finite, at: Quantity })),
        glow: Schema.optionalKey(Decoration.Glow),
    }),
) {
    static view<Msg>(h: Pick<Html.Tags<Msg>, 'span'>, options: (typeof Connector)['~type.make.in']) {
        const joined = Connector.make(options, { disableChecks: true });
        const { from, to, axis, bend, width, dashes, paint, drawn, along, glow } = joined;
        const room = width + Decoration.gaussianReach(glow?.blur);
        const near = 50 * bend;
        const [leaving, arriving] =
            axis === 'x'
                ? ([
                      [near, 0],
                      [100 - near, 100],
                  ] as const)
                : ([
                      [0, near],
                      [100, 100 - near],
                  ] as const);
        const line = svgImage({}, [
            {
                name: 'foreignObject',
                attributes: { width: '100%', height: '100%' },
                children: [
                    {
                        name: 'svg',
                        attributes: { viewBox: '0 0 100 100', preserveAspectRatio: 'none', style: `position:absolute;inset:${room}px;width:calc(100% - ${2 * room}px);height:calc(100% - ${2 * room}px);min-width:.1px;min-height:.1px;overflow:visible` },
                        children: [
                            { name: 'path', attributes: { d: `M0 0C${leaving.join(' ')} ${arriving.join(' ')} 100 100`, fill: 'none', stroke: '#000', 'stroke-width': width, 'stroke-linecap': dashes === undefined ? 'round' : 'butt', 'stroke-dasharray': (dashes ?? []).join(' '), 'vector-effect': 'non-scaling-stroke' } },
                        ],
                    },
                ],
            },
        ]);
        const place = ([x, y]: readonly [number, number]) => [x, y].map((share) => `calc(${room}px + ${share / 100} * (100% - ${2 * room}px))`).join(' ');
        const background = paint.map(Paint.toCss).join(', ');
        const shape = h.span
            .style({ mask: line, ...(along === undefined && { background }) })
            .children(along !== undefined && h.span.style({ background, inlineSize: `${along.size}px`, aspectRatio: '1', inset: 'auto', offsetPath: `shape(from ${place([0, 0])}, curve to ${place([100, 100])} with ${place(leaving)} / ${place(arriving)})`, offsetDistance: `calc(${Quantity.toCss(along.at)} * 100%)` }));
        const rest = `calc((1 - ${Quantity.toCss(drawn)}) * 100%)`;
        const uncovered = axis === 'x' ? `inset(0 ${rest} 0 0)` : `inset(0 0 ${rest} 0)`;
        const edge = (side: 'x' | 'y', end: typeof End.Type, inward: 1 | -1) => `calc(anchor(${end.anchor} ${end[side] * 100}%) + ${inward * end.offset[side] - room}px)`;
        return Array.cartesianWith([1, -1], [1, -1], (x, y) => {
            const [left, right] = x > 0 ? [from, to] : [to, from];
            const [top, bottom] = y > 0 ? [from, to] : [to, from];
            const hidden = [y, x].map((sign) => `max(0px, (${2 * room - sign * LEAST}px - 100%) * 1e6)`).join(' ');
            return Decoration.view(h, 'connector', joined, { top: edge('y', top, 1), right: edge('x', right, -1), bottom: edge('y', bottom, -1), left: edge('x', left, 1), clipPath: `inset(${hidden} 0 0)` }, [
                h.span.style({ scale: `${x} ${y}`, ...(drawn !== 1 && { clipPath: uncovered }) }).children(...Decoration.lit(h, glow, shape)),
            ]);
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Connector };
