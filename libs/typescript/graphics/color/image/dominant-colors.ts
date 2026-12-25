import { deltaEOK } from '@texel/color';
import { spaces, to } from 'colorjs.io/fn';
import { Array, Number, Order, Record, Result, Struct, pipe } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import type { Raster } from '#/image/raster';

// --- [TYPES] ---------------------------------------------------------------------------

type Point = { readonly weight: number; readonly lab: number[] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const BY_WEIGHT = Order.mapInput(Number.Order, ({ weight }: { readonly weight: number }) => weight);

const seeds = (points: Array.NonEmptyReadonlyArray<Point>, count: number): Array.NonEmptyReadonlyArray<number[]> => {
    const spread = (chosen: Array.NonEmptyReadonlyArray<number[]>, scored: Array.NonEmptyReadonlyArray<Point & { readonly nearest: number }>): Array.NonEmptyReadonlyArray<number[]> => {
        const farthest = Array.max(
            scored,
            Order.mapInput(Number.Order, ({ weight, nearest }) => weight * nearest ** 2),
        );
        return chosen.length >= count || farthest.nearest === 0
            ? chosen
            : spread(
                  Array.append(chosen, farthest.lab),
                  Array.map(scored, (point) => ({ ...point, nearest: Number.min(point.nearest, deltaEOK(point.lab, farthest.lab)) })),
              );
    };
    const { lab } = Array.max(points, BY_WEIGHT);
    return spread(
        [lab],
        Array.map(points, (point) => ({ ...point, nearest: deltaEOK(point.lab, lab) })),
    );
};

const cluster = (points: Array.NonEmptyReadonlyArray<Point>, centroids: Array.NonEmptyReadonlyArray<number[]>, cost = Number.Number.POSITIVE_INFINITY): Array.NonEmptyReadonlyArray<Point> => {
    const assigned = Array.map(points, (point) => {
        const distances = Array.map(centroids, (centroid) => deltaEOK(point.lab, centroid));
        const distance = Array.min(distances, Number.Order);
        return { ...point, distance, index: distances.indexOf(distance) };
    });
    const members = Map.groupBy(assigned, Struct.get('index'));
    const clusters = Array.map(centroids, (centroid, index) => {
        const held = members.get(index) ?? [];
        const weight = Number.sumAll(held.map(Struct.get('weight')));
        return { weight, lab: weight > 0 ? centroid.map((_, axis) => Number.sumAll(held.map((point) => point.weight * (point.lab[axis] ?? 0))) / weight) : centroid };
    });
    const spent = Number.sumAll(assigned.map(({ weight, distance }) => weight * distance ** 2));
    return spent < cost ? cluster(points, Array.map(clusters, Struct.get('lab')), spent) : clusters;
};

const dominantColors = (raster: Raster, { count = 5 }: { readonly count?: number | undefined } = {}): Result.Result<Array.NonEmptyReadonlyArray<{ readonly color: Color; readonly share: number }>, ColorError> => {
    const points = Record.values(Array.groupBy(raster.toPlain(), ({ coords }) => coords.join(',')))
        .map((group) => ({ weight: Number.sumAll(group.map(({ alpha }) => alpha ?? 1)), lab: to(Array.headNonEmpty(group), spaces.OKLab).coords.map((coord) => coord ?? 0) }))
        .filter(({ weight }) => weight > 0);
    return Array.match(points, {
        onEmpty: () => Result.fail(ColorError.of({ _tag: 'Range', expected: 1, received: 0 }, 'pixels')),
        onNonEmpty: (present) => {
            const total = Number.sumAll(present.map(Struct.get('weight')));
            return Result.succeed(
                pipe(
                    cluster(present, seeds(present, count)),
                    Array.sort(Order.flip(BY_WEIGHT)),
                    Array.map(({ weight, lab: [l = 0, a = 0, b = 0] }) => ({ color: Color.of(spaces.OKLab, [l, a, b]), share: weight / total })),
                ),
            );
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { dominantColors };
