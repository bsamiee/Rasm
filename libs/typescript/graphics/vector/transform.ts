import { Array, Function, Match, Number, Option, Result, Schema, Struct } from 'effect';
import { applyToPoint, applyToPoints, compose, decomposeTSR, flipOrigin, flipX, flipY, fromDefinition, fromTransformAttribute, fromTriangles, identity, inverse, rotate, rotateDEG, scale, shear, skew, toCSS, toSVG, translate } from 'transformation-matrix';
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

    static readonly identity = Transform.make(identity());
    static readonly of = (a: number, b: number, c: number, d: number, e: number, f: number): Transform => Transform.make({ a, b, c, d, e, f });
    static readonly translate = (tx: number, ty = 0): Transform => Transform.make(translate(tx, ty));
    static readonly scale = (sx: number, sy = sx, origin?: Point): Transform => Transform.make(scale(sx, sy, origin?.x, origin?.y));
    static readonly rotate = (radians: number, origin?: Point): Transform => Transform.make(rotate(radians, origin?.x, origin?.y));
    static readonly rotateDeg = (degrees: number, origin?: Point): Transform => Transform.make(rotateDEG(degrees, origin?.x, origin?.y));
    static readonly skew = (ax: number, ay: number): Transform => Transform.make(skew(ax, ay));
    static readonly shear = (shx: number, shy: number): Transform => Transform.make(shear(shx, shy));
    static readonly flipX = (): Transform => Transform.make(flipX());
    static readonly flipY = (): Transform => Transform.make(flipY());
    static readonly flipOrigin = (): Transform => Transform.make(flipOrigin());
    static readonly compose = (...transforms: readonly Transform[]): Transform => Transform.make(compose([identity(), ...transforms]));
    static readonly fromTriangles = (from: readonly [Point, Point, Point], to: readonly [Point, Point, Point]): Option.Option<Transform> => Option.liftThrowable(fromTriangles)([...from], [...to]).pipe(Option.flatMap(Schema.decodeOption(Transform)));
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

    // --- [PROPERTIES]

    get determinant(): number {
        return this.a * this.d - this.b * this.c;
    }
    get isIdentity(): boolean {
        return this.a === 1 && this.b === 0 && this.c === 0 && this.d === 1 && this.e === 0 && this.f === 0;
    }
    get isInvertible(): boolean {
        return this.determinant !== 0 && Number.Number.isFinite(this.determinant);
    }

    // --- [OPERATIONS]

    inverse(): Option.Option<Transform> {
        return Option.liftPredicate(this, Struct.get('isInvertible')).pipe(Option.map(inverse), Option.flatMap(Schema.decodeOption(Transform)));
    }
    applyPoint(point: Point): Point {
        return applyToPoint(this, point);
    }
    applyPoints(points: readonly Point[]): readonly Point[] {
        return applyToPoints(this, [...points]);
    }
    applyBox(box: Box): Box {
        return Option.getOrElse(Box.fromPoints(this.applyPoints(box.corners())), () => Box.zero);
    }
    decompose(flipHorizontal = false, flipVertical = false) {
        const {
            translate: { tx, ty },
            scale: { sx, sy },
            rotation: { angle },
        } = decomposeTSR(this, flipVertical, flipHorizontal);
        return { translate: Point.of(tx, ty), scale: { x: sx, y: sy }, rotation: angle };
    }
    toRowMajor(): readonly [readonly [number, number, number], readonly [number, number, number]] {
        return [
            [this.a, this.c, this.e],
            [this.b, this.d, this.f],
        ];
    }
    toSvg(): string {
        return toSVG(this);
    }
    toCss(): string {
        return toCSS(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Transform };
