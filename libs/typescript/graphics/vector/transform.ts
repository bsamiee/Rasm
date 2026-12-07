import { Array, Function, Match, Number, Option, Result, Schema, Struct } from 'effect';
import { applyToPoints, compose, fromDefinition, fromTransformAttribute, identity, inverse } from 'transformation-matrix';
import { Box } from '#/box';
import { VectorError } from '#/errors';
import { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALIGN = { Min: 0, Mid: 0.5, Max: 1 };
const FIT = { meet: Math.min, slice: Math.max };

// --- [MODELS] --------------------------------------------------------------------------

const Align = Schema.Literals(Struct.keys(ALIGN));
const Fit = Schema.Literals(Struct.keys(FIT));
const AspectRatio = Schema.Union([Schema.TemplateLiteralParser(['x', Align, 'Y', Align]), Schema.TemplateLiteralParser(['x', Align, 'Y', Align, ' ', Fit])]);

class Transform extends Schema.Class<Transform, { readonly brand: unique symbol }>('Transform')({
    a: Schema.Finite,
    b: Schema.Finite,
    c: Schema.Finite,
    d: Schema.Finite,
    e: Schema.Finite,
    f: Schema.Finite,
}) {
    // --- [SCHEMAS]

    static readonly PreserveAspectRatio = Schema.Union([Schema.Literal('none'), Schema.toEncoded(AspectRatio)]);

    // --- [CONSTRUCTORS]

    static readonly parse = (svgTransform: string): Result.Result<Transform, VectorError> =>
        Result.try({ try: () => compose([identity(), ...fromDefinition(Option.getOrElse(Option.fromNullishOr(fromTransformAttribute(svgTransform)), Array.empty))]), catch: Function.identity }).pipe(Result.flatMap(Schema.decodeResult(Transform)), Result.mapError(VectorError.of('InvalidTransform', svgTransform)));
    static readonly viewport = (viewBox: Box, viewport: Box | Box['size'], preserveAspectRatio: typeof Transform.PreserveAspectRatio.Type = 'xMidYMid meet'): Transform => {
        const target = Box.make({ x: 0, y: 0, ...viewport });
        const stretch = Point.of(target.width / viewBox.width, target.height / viewBox.height);
        const { factor, align } = Match.value({ empty: viewBox.isEmpty, aspect: Schema.decodeUnknownOption(AspectRatio)(preserveAspectRatio) }).pipe(
            Match.when({ empty: true }, () => ({ factor: Point.of(1, 1), align: Point.zero })),
            Match.when({ aspect: Option.isSome }, ({ aspect }) => {
                const [, alignX, , alignY, , fit = 'meet'] = aspect.value;
                const uniform = FIT[fit](stretch.x, stretch.y);
                return { factor: Point.of(uniform, uniform), align: Point.of(ALIGN[alignX], ALIGN[alignY]) };
            }),
            Match.orElse(() => ({ factor: stretch, align: Point.zero })),
        );
        return Transform.make({ a: factor.x, b: 0, c: 0, d: factor.y, e: target.x + (target.width - viewBox.width * factor.x) * align.x - viewBox.x * factor.x, f: target.y + (target.height - viewBox.height * factor.y) * align.y - viewBox.y * factor.y });
    };

    // --- [OPERATIONS]

    inverse(): Option.Option<Transform> {
        return Option.liftPredicate(this, ({ a, b, c, d }) => Number.Number.isFinite(a * d - b * c)).pipe(Option.map(inverse), Option.flatMap(Schema.decodeOption(Transform)));
    }
    applyBox(box: Box): Box {
        return Option.getOrElse(Box.fromPoints(applyToPoints(this, Array.cartesianWith([box.minX, box.maxX], [box.minY, box.maxY], Point.of))), () => Box.zero);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Transform };
