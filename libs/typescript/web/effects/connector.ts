import { Effect, Schema } from 'effect';
import type { Html } from 'effect/ui/html';
import { Decoration } from '#/decoration';
import { Paint } from '#/paint';
import { svgImage } from '#/svg-image';

// --- [TYPES] ---------------------------------------------------------------------------

const End = Schema.Struct({ anchor: Schema.TemplateLiteral(['--', Schema.String]), x: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0.5))), y: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0.5))) });

const Options = Schema.Struct({
    ...Decoration.fields,
    from: End,
    to: End,
    rises: Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false))),
    axis: Schema.Literals(['x', 'y']).pipe(Schema.withConstructorDefault(Effect.succeed('x'))),
    bend: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    width: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(2))),
    paint: Schema.NonEmptyArray(Paint),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const Connector = Object.assign(Options, {
    view: <Msg>(h: Pick<Html.Tags<Msg>, 'span'>, options: (typeof Options)['~type.make.in']) => {
        const joined = Options.make(options, { disableChecks: true });
        const { from, to, rises, axis, bend, width, paint } = joined;
        const edge = (side: 'x' | 'y') => `calc(min(${[from, to].map((end) => `anchor(${end.anchor} ${end[side] * 100}%)`).join(', ')}) - ${width + 0.5}px)`;
        const start = rises ? 100 : 0;
        const end = 100 - start;
        const near = 50 * bend;
        const far = 100 - near;
        const curve = axis === 'x' ? `C${near} ${start} ${far} ${end}` : `C0 ${rises ? far : near} 100 ${rises ? near : far}`;
        const line = svgImage({ viewBox: '0 0 100 100', preserveAspectRatio: 'none', overflow: 'visible' }, [{ name: 'path', attributes: { d: `M0 ${start}${curve} 100 ${end}`, fill: 'none', stroke: '#000', 'stroke-width': width, 'stroke-linecap': 'round', 'vector-effect': 'non-scaling-stroke' } }]);
        return Decoration.view(h, 'connector', joined, { top: edge('y'), right: edge('x'), bottom: edge('y'), left: edge('x') }, [h.span.style({ background: paint.map(Paint.toCss).join(', '), mask: `${line} 0 0 / 100% 100% no-repeat content-box`, padding: `${width}px` })]);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Connector };
