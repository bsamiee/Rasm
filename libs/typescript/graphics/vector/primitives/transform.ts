import { Effect, Number, Option, Predicate, Result, Schema, SchemaIssue, SchemaParser, SchemaTransformation, Struct } from 'effect';
import { applyToPoint, compose, fromDefinition, fromTransformAttribute, identity, inverse, scale, skew, toSVG, translate } from 'transformation-matrix';
import { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';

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
                decode: (text, options) => Result.try({ try: () => compose([identity(), ...fromDefinition(fromTransformAttribute(text))]), catch: (cause) => new SchemaIssue.InvalidValue({ message: `SVG transform list: ${Predicate.isError(cause) ? cause.message : ''}`, cause }, text, options) }).pipe(Effect.fromResult),
                encode: (matrix) => Effect.succeed(toSVG(matrix)),
            }),
        ),
    );

    static readonly identity = Transform.make(identity());
    static readonly fromTuple = ([a, b, c, d, e, f]: readonly [a: number, b: number, c: number, d: number, e: number, f: number]): Transform => Transform.make({ a, b, c, d, e, f });
    static readonly translate = ({ x, y }: Point): Transform => Transform.make(translate(x, y));
    static readonly scale = (factor: number | Point, about = Point.zero): Transform => {
        const { x, y } = Predicate.isNumber(factor) ? Point.of(factor, factor) : factor;
        return Transform.make(scale(x, y, about.x, about.y));
    };
    static readonly rotate = (angle: number, about = Point.zero): Transform => {
        const x = snapToZero(Math.cos(angle));
        const y = snapToZero(Math.sin(angle));
        return Transform.make({ a: x, b: y, c: 0 - y, d: x, e: about.x - about.x * x + about.y * y, f: about.y - about.x * y - about.y * x });
    };
    static readonly skew = (x: number, y: number): Transform => Transform.make(skew(x, y));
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

    get determinant(): number {
        return this.a * this.d - this.b * this.c;
    }

    compose(next: Transform): Transform {
        return Transform.make(compose(next, this));
    }
    decompose(): { readonly scale: Point; readonly skew: number; readonly rotation: number; readonly translation: Point } {
        const { a, b, c, d, e, f, determinant } = this;
        const stretch = Math.hypot(a, b);
        return {
            scale: Point.of(
                stretch,
                Option.getOrElse(Number.divide(determinant, stretch), () => Math.hypot(c, d)),
            ),
            skew: Math.atan2((a * c + b * d) * Math.sign(determinant), Math.abs(determinant)),
            rotation: stretch === 0 ? Math.atan2(-c, d) : Math.atan2(b, a),
            translation: Point.of(e, f),
        };
    }
    inverse(): Option.Option<Transform> {
        return decodeTransform(inverse(this));
    }
    apply(point: Point): Point {
        return applyToPoint(this, point);
    }
    toTuple(): [a: number, b: number, c: number, d: number, e: number, f: number] {
        return [this.a, this.b, this.c, this.d, this.e, this.f];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const snapToZero = (ratio: number): number => (Math.abs(ratio) < 4 * Number.Number.EPSILON ? 0 : ratio);

const frame = ([origin, along, across]: readonly [Point, Point, Point?]) => {
    const u = Point.subtract(along, origin);
    const v = across === undefined ? Point.perpendicular(u) : Point.subtract(across, origin);
    return { a: u.x, b: u.y, c: v.x, d: v.y, e: origin.x, f: origin.y };
};

const decodeAlignment = SchemaParser.decodeUnknownEffect(Alignment);
const decodeTransform = Schema.decodeOption(Transform);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Transform };
