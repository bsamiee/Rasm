import { Array, Effect, Option, Result, Schema, SchemaIssue, SchemaParser, SchemaTransformation, Struct } from 'effect';
import { applyToPoint, compose, fromDefinition, fromTransformAttribute, identity, inverse, scale, toSVG, translate } from 'transformation-matrix';
import { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';
import { Quad } from '#/primitives/quad';

// --- [VALUES] --------------------------------------------------------------------------

const ALIGN = { Min: 0, Mid: 0.5, Max: 1 } as const;
const FIT = { meet: Math.min, slice: Math.max } as const;
const ATTRIBUTE = new RegExp(String.raw`^\s*(?:defer\s+)?(?:none|x(${Struct.keys(ALIGN).join('|')})Y(${Struct.keys(ALIGN).join('|')}))(?:\s+(${Struct.keys(FIT).join('|')}))?\s*$`, 'u');

// --- [TYPES] ---------------------------------------------------------------------------

const Align = Schema.Literals(Struct.keys(ALIGN));

const Alignment = Schema.TaggedUnion({ None: {}, Uniform: { x: Align, y: Align, fit: Schema.Literals(Struct.keys(FIT)) } });

class Transform extends Schema.Class<Transform, { readonly brand: unique symbol }>('Transform')({ a: Schema.Finite, b: Schema.Finite, c: Schema.Finite, d: Schema.Finite, e: Schema.Finite, f: Schema.Finite }) {
    static readonly Alignment = Alignment;
    static readonly PreserveAspectRatio = Schema.String.pipe(
        Schema.decodeTo(
            Alignment,
            SchemaTransformation.transformEffect({
                decode: (text, options) =>
                    Option.match(Option.fromNullishOr(ATTRIBUTE.exec(text)), {
                        onNone: () => Effect.fail(new SchemaIssue.InvalidValue({ expected: 'preserveAspectRatio grammar' }, text, options)),
                        onSome: ([, x, y, fit = 'meet']) => decodeAlignment(x === undefined ? { _tag: 'None' } : { _tag: 'Uniform', x, y, fit }, options),
                    }),
                encode: (alignment) => Effect.succeed(Alignment.match(alignment, { None: () => 'none', Uniform: ({ x, y, fit }) => `x${x}Y${y} ${fit}` })),
            }),
        ),
    );
    static readonly Svg = Schema.String.pipe(
        Schema.decodeTo(
            Transform,
            SchemaTransformation.transformEffect({
                decode: (text, options) => Result.try({ try: () => compose([identity(), ...fromDefinition(fromTransformAttribute(text))]), catch: () => new SchemaIssue.InvalidValue({ expected: 'SVG transform list grammar' }, text, options) }).pipe(Effect.fromResult),
                encode: (matrix) => Effect.succeed(toSVG(matrix)),
            }),
        ),
    );

    static readonly between = <const Points extends readonly [Point, Point] | readonly [Point, Point, Point]>(from: Points, to: Points): Option.Option<Transform> => decodeTransform(compose(frame(to), inverse(frame(from))));
    static readonly viewport = (viewBox: Box, viewport: Box | Box['size'], alignment: typeof Alignment.Type = Alignment.cases.Uniform.make({ x: 'Mid', y: 'Mid', fit: 'meet' })): Option.Option<Transform> =>
        Option.liftPredicate(viewBox, (box) => !box.isEmpty).pipe(
            Option.map((box) => {
                const target = Box.make({ x: 0, y: 0, ...viewport });
                const stretch = Point.of(target.width / box.width, target.height / box.height);
                const { factor, anchor } = Alignment.match(alignment, { None: () => ({ factor: stretch, anchor: Point.zero }), Uniform: ({ x, y, fit }) => ({ factor: Point.of(FIT[fit](stretch.x, stretch.y), FIT[fit](stretch.x, stretch.y)), anchor: Point.of(ALIGN[x], ALIGN[y]) }) });
                return Transform.make(compose(translate(target.x + (target.width - box.width * factor.x) * anchor.x, target.y + (target.height - box.height * factor.y) * anchor.y), scale(factor.x, factor.y), translate(-box.x, -box.y)));
            }),
        );

    inverse(): Option.Option<Transform> {
        return decodeTransform(inverse(this));
    }
    apply(point: Point): Point {
        return applyToPoint(this, point);
    }
    applyBox(box: Box): Box {
        return Box.fromPoints(Array.map(Quad.fromBox(box).corners, (corner) => this.apply(corner))).value;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const frame = ([origin, along, across]: readonly [Point, Point, Point?]) => {
    const u = Point.subtract(along, origin);
    const v = across === undefined ? Point.perpendicular(u) : Point.subtract(across, origin);
    return { a: u.x, b: u.y, c: v.x, d: v.y, e: origin.x, f: origin.y };
};

const decodeAlignment = SchemaParser.decodeUnknownEffect(Alignment);
const decodeTransform = Schema.decodeOption(Transform);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Transform };
