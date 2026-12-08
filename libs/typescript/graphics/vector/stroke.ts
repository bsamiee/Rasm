import { EndType, FillRule, inflatePathsD, JoinType, unionD } from 'clipper2-ts';
import { Array, Effect, Number, Schema, Tuple } from 'effect';
import { Box } from '#/box';
import { Path } from '#/path';
import type { Point } from '#/point';
import { polygons } from '#/polygons';

// --- [MODELS] --------------------------------------------------------------------------

class Stroke extends Schema.Class<Stroke, { readonly brand: unique symbol }>('Stroke')({
    width: Box.Size.fields.width.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    cap: Schema.Literals([EndType.Butt, EndType.Round, EndType.Square]).pipe(Schema.withConstructorDefault(Effect.succeed(EndType.Butt))),
    join: Schema.Enum(JoinType).pipe(Schema.withConstructorDefault(Effect.succeed(JoinType.Miter))),
    miterLimit: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(4))),
    dashArray: Schema.Array(Box.Size.fields.width).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    dashOffset: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    tolerance: Schema.optionalKey(Schema.Finite),
    precision: Schema.optionalKey(Schema.Finite),
    arcTolerance: Schema.optionalKey(Schema.Finite),
}) {
    // --- [OPERATIONS]

    dash(path: Path): Path {
        const pattern = this.dashArray.length % 2 === 1 ? [...this.dashArray, ...this.dashArray] : this.dashArray;
        const cycle = Math.sumPrecise(pattern);
        const phase = ((this.dashOffset % cycle) + cycle) % cycle;
        const [, dashes] = Array.mapAccum(Array.chunksOf(pattern, 2), -phase, (start, [dash, gap = 0]) => [start + dash + gap, Tuple.make(start, start + dash)]);
        return cycle > 0 && Number.Number.isFinite(cycle)
            ? Path.make({
                  contours: path.contours.flatMap((contour) => {
                      const single = Path.make({ contours: [contour] });
                      const length = single.length();
                      return length + cycle > length ? single.slice(...Array.makeBy(Math.ceil((length + phase) / cycle), (round) => dashes.map(([from, to]) => Tuple.make(round * cycle + from, round * cycle + to))).flat()).contours : [contour];
                  }),
              })
            : path;
    }
    expand(path: Path): Path {
        const { precision, rings } = polygons([path], { pad: this.width, minFeature: this.width / 2, tolerance: this.tolerance, precision: this.precision });
        const { closed, open } = rings(this.width > 0 ? this.dash(path) : Path.empty, 2);
        return Path.fromPolygons(
            unionD(
                [Tuple.make(closed, EndType.Joined), Tuple.make(open, this.cap)].flatMap(([paths, end]) => inflatePathsD(paths, this.width / 2, this.join, end, this.miterLimit, precision, this.arcTolerance)),
                FillRule.NonZero,
                precision,
            ),
        );
    }
    contains(path: Path, point: Point): boolean {
        return this.expand(path).containsPoint(point);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stroke };
