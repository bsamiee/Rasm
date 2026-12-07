import { Function, Match, Option, Result, Schema, Struct } from 'effect';
import { applyToPoint, applyToPoints, compose, decomposeTSR, flipOrigin, flipX, flipY, fromDefinition, fromTransformAttribute, fromTriangles, identity, inverse, rotate, rotateDEG, scale, shear, skew, toCSS, toSVG, translate } from 'transformation-matrix';
import { Box } from '#/box';
import { VectorError } from '#/error';
import { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALIGN_X = { xMin: 0, xMid: 0.5, xMax: 1 } as const;
const ALIGN_Y = { YMin: 0, YMid: 0.5, YMax: 1 } as const;
const SCALE_MODE = { meet: Math.min, slice: Math.max } as const;
const AlignX = Schema.Literals(Struct.keys(ALIGN_X));
const AlignY = Schema.Literals(Struct.keys(ALIGN_Y));
const MeetOrSlice = Schema.Literals(Struct.keys(SCALE_MODE));
const Align = Schema.TemplateLiteral([AlignX, AlignY]);
const ParsedAspectRatio = Schema.Union([Schema.TemplateLiteralParser([AlignX, AlignY, ' ', MeetOrSlice]), Schema.TemplateLiteralParser([AlignX, AlignY])]);

// --- [MODELS] --------------------------------------------------------------------------

class Transform extends Schema.Class<Transform, { readonly brand: unique symbol }>('Transform')({
    a: Schema.Finite,
    b: Schema.Finite,
    c: Schema.Finite,
    d: Schema.Finite,
    e: Schema.Finite,
    f: Schema.Finite,
}) {
    // --- [SCHEMAS]

    static readonly PreserveAspectRatio = Schema.Union([Schema.Literal('none'), Align, Schema.TemplateLiteral([Align, ' ', MeetOrSlice])]);
    static readonly identity = Transform.make(identity());

    // --- [CONSTRUCTORS]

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
    static readonly compose = (...transforms: readonly Transform[]): Transform => (transforms.length === 0 ? Transform.identity : Transform.make(compose([...transforms])));
    static readonly fromTriangles = (from: readonly [Point, Point, Point], to: readonly [Point, Point, Point]): Option.Option<Transform> => Option.liftThrowable(fromTriangles)([...from], [...to]).pipe(Option.flatMap(Schema.decodeOption(Transform)));
    static readonly parse = (svgTransform: string): Result.Result<Transform, VectorError> => {
        const trimmed = svgTransform.trim();
        const fail = VectorError.of('InvalidTransform', svgTransform);
        return trimmed.length === 0
            ? Result.succeed(Transform.identity)
            : Result.try({
                  try: () => {
                      const matrices = fromDefinition(fromTransformAttribute(trimmed));
                      return matrices.length === 0 ? identity() : compose(matrices);
                  },
                  catch: fail,
              }).pipe(Result.flatMap(Function.flow(Schema.decodeResult(Transform), Result.mapError(fail))));
    };
    static readonly viewport = (viewBox: Box, viewport: Box | typeof Box.Size.Type, preserveAspectRatio: typeof Transform.PreserveAspectRatio.Type = 'xMidYMid meet'): Transform => {
        const target = 'x' in viewport ? viewport : Box.of(0, 0, viewport.width, viewport.height);
        return viewBox.isEmpty ? Transform.translate(target.x - viewBox.x, target.y - viewBox.y) : viewportTransform(viewBox, target, preserveAspectRatio);
    };

    // --- [PROPERTIES]

    get determinant(): number {
        return this.a * this.d - this.b * this.c;
    }
    get isIdentity(): boolean {
        return this.a === 1 && this.b === 0 && this.c === 0 && this.d === 1 && this.e === 0 && this.f === 0;
    }
    get isInvertible(): boolean {
        return this.determinant !== 0 && Number.isFinite(this.determinant);
    }

    // --- [OPERATIONS]

    inverse(): Option.Option<Transform> {
        return this.isInvertible ? Schema.decodeOption(Transform)(inverse(this)) : Option.none();
    }
    andThen(next: Transform): Transform {
        return Transform.make(compose(next, this));
    }
    compose(other: Transform): Transform {
        return Transform.make(compose(this, other));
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
    decompose(flipHorizontal = false, flipVertical = false): { readonly translate: Point; readonly scale: { readonly x: number; readonly y: number }; readonly rotation: number } {
        const { translate: t, scale: s, rotation } = decomposeTSR(this, flipHorizontal, flipVertical);
        return { translate: Point.of(t.tx, t.ty), scale: { x: s.sx, y: s.sy }, rotation: rotation.angle };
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const viewportTransform = (viewBox: Box, target: Box, preserveAspectRatio: typeof Transform.PreserveAspectRatio.Type): Transform => {
    const scaleX = target.width / viewBox.width;
    const scaleY = target.height / viewBox.height;
    return Match.value(preserveAspectRatio).pipe(
        Match.when('none', () => Transform.make({ a: scaleX, b: 0, c: 0, d: scaleY, e: target.x - viewBox.x * scaleX, f: target.y - viewBox.y * scaleY })),
        Match.orElse((ratio) => {
            const [alignX, alignY, , mode] = Option.getOrElse(Schema.decodeOption(ParsedAspectRatio)(ratio), () => ['xMid', 'YMid', ' ', 'meet'] as const);
            const uniform = SCALE_MODE[mode ?? 'meet'](scaleX, scaleY);
            const offsetX = (target.width - viewBox.width * uniform) * ALIGN_X[alignX];
            const offsetY = (target.height - viewBox.height * uniform) * ALIGN_Y[alignY];
            return Transform.make({ a: uniform, b: 0, c: 0, d: uniform, e: target.x + offsetX - viewBox.x * uniform, f: target.y + offsetY - viewBox.y * uniform });
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Transform };
