import { booleanOpD, ClipType, EndType, inflatePathsD, JoinType } from 'clipper2-ts';
import { Array, Effect, Number, Option, Schema, String, Tuple } from 'effect';
import { Box } from '#/box';
import { Clipper } from '#/clipper';
import { Path } from '#/path';
import type { Point } from '#/point';

// --- [MODELS] --------------------------------------------------------------------------

class Stroke extends Schema.Class<Stroke, { readonly brand: unique symbol }>('Stroke')({
    width: Box.Size.fields.width.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    cap: Schema.Literals(['butt', 'round', 'square']).pipe(Schema.withConstructorDefault(Effect.succeed('butt'))),
    join: Schema.Literals(['miter', 'round', 'bevel', 'square']).pipe(Schema.withConstructorDefault(Effect.succeed('miter'))),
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
        const singles = path.contours.map((contour) => Path.make({ contours: [contour] }));
        const total = Number.ReducerMax.combineAll([0, ...singles.map((single) => single.length())]);
        return cycle > 0 && Number.Number.isFinite(cycle) && total > 0 && Number.Number.isFinite(total) && total + cycle > total
            ? Path.make({ contours: singles.flatMap((single) => Array.makeBy(Math.ceil((single.length() + phase) / cycle), (round) => dashes.flatMap(([from, to]) => single.slice(round * cycle + from, round * cycle + to).contours)).flat()) })
            : path;
    }
    expand(path: Path): Path {
        const { tolerance, precision } = Clipper.metrics([path], { pad: this.width, minFeature: this.width / 2, tolerance: this.tolerance, precision: this.precision });
        const { closed, open } = Clipper.toPaths(this.width > 0 ? this.dash(path) : Path.empty, tolerance, 2);
        const join = JoinType[String.capitalize(this.join)];
        return Clipper.fromPaths(
            booleanOpD(
                ClipType.Union,
                [...inflatePathsD(closed, this.width / 2, join, EndType.Joined, this.miterLimit, precision, this.arcTolerance), ...inflatePathsD(open, this.width / 2, join, EndType[String.capitalize(this.cap)], this.miterLimit, precision, this.arcTolerance)],
                null,
                Clipper.fillRules.nonzero,
                precision,
            ),
        );
    }
    contains(path: Path, point: Point): boolean {
        return Option.exists(this.dash(path).closestPoint(point), ({ distance }) => distance <= this.width / 2);
    }
    bounds(path: Path): Option.Option<Box> {
        return this.expand(path).bounds();
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stroke };
