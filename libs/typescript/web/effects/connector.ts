import { Array, Effect, Schema } from 'effect';
import type { Html } from 'effect/ui/html';
import { Decoration } from '#/decoration';
import { Paint } from '#/paint';
import { Quantity } from '#/quantity';
import { SvgNode } from '#/svg-node';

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
        drawnShare: Quantity.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
        beam: Schema.optionalKey(Decoration.Beam),
        glow: Schema.optionalKey(Decoration.Glow),
    }),
) {
    static view<Msg>(h: Pick<Html.Tags<Msg>, 'span'>, options: (typeof Connector)['~type.make.in']) {
        const connector = Connector.make(options, { disableChecks: true });
        const { from, to, axis, bend, width, dashes, paint, drawnShare, beam, glow } = connector;
        const room = Math.ceil(width + Decoration.extent(connector));
        const alongAxis = <Side>(main: Side, cross: Side) => (axis === 'x' ? [main, cross] : [cross, main]);
        const startControl = alongAxis(bend / 2, 0);
        const endControl = alongAxis(1 - bend / 2, 1);
        const path = { d: `M0 0C${startControl.join(' ')} ${endControl.join(' ')} 1 1`, fill: 'none', stroke: '#000', 'stroke-width': width, 'stroke-linecap': dashes === undefined ? 'round' : 'butt', 'stroke-dasharray': (dashes ?? []).join(' '), 'vector-effect': 'non-scaling-stroke' };
        const inner = { viewBox: '0 0 1 1', preserveAspectRatio: 'none', style: `position:absolute;inset:${room}px;width:calc(100% - ${2 * room}px);height:calc(100% - ${2 * room}px);min-width:.1px;min-height:.1px;overflow:visible` };
        const mask = SvgNode.image({}, { name: 'foreignObject', attributes: { width: '100%', height: '100%' }, children: [{ name: 'svg', attributes: inner, children: [{ name: 'path', attributes: path }] }] });
        const place = (point: readonly number[]) => point.map((share) => `calc(${room}px + ${share} * (100% - ${2 * room}px))`).join(' ');
        const shape = beam === undefined ? h.span.style({ mask, background: paint.map(Paint.toCss).join(', ') }) : h.span.style({ mask }).children(Decoration.light(h, paint, beam, `shape(from ${place([0, 0])}, curve to ${place([1, 1])} with ${place(startControl)} / ${place(endControl)})`));
        const clipPath = `inset(0 ${alongAxis(`calc((1 - ${Quantity.toCss(drawnShare)}) * 100%)`, '0').join(' ')} 0)`;
        const anchorOffset = (side: 'x' | 'y', { anchor, offset, ...end }: typeof End.Type, inward: 1 | -1) => `(anchor(${anchor} ${end[side] * 100}%) + ${inward * offset[side]}px)`;
        const nearEdge = (side: 'x' | 'y', end: typeof End.Type) => `calc${anchorOffset(side, end, 1)}`;
        const farEdge = (side: 'x' | 'y', before: typeof End.Type, end: typeof End.Type, level: number) => `calc(${anchorOffset(side, end, -1)} - ${room}px * clamp(-1, 2 * sign(${anchorOffset(side, before, -1)} - ${anchorOffset(side, end, -1)}) + ${level}, 1))`;
        return Array.cartesianWith([1, -1], [1, -1], (x, y) => {
            const [left, right] = x > 0 ? [from, to] : [to, from];
            const [top, bottom] = y > 0 ? [from, to] : [to, from];
            return Decoration.view(h, 'connector', { ...connector, bleed: room }, { top: nearEdge('y', top), right: farEdge('x', left, right, x), bottom: farEdge('y', top, bottom, y), left: nearEdge('x', left) }, [h.span.style({ scale: `${x} ${y}`, clipPath }).children(...Decoration.withGlow(h, glow, shape))]);
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Connector };
