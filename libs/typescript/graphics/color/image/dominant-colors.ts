import { deltaEOK } from '@texel/color';
import { RGBColorSpace, spaces } from 'colorjs.io/fn';
import { Array, Number, Option, Order, Result, Struct } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import { Bitmap } from '#/image/bitmap';

// --- [VALUES] --------------------------------------------------------------------------

const LEVELS = Math.ceil(1 / Color.jnd);

// --- [TYPES] ---------------------------------------------------------------------------

type Point = { readonly weight: number; readonly lab: number[] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const BY_WEIGHT = Order.mapInput(Number.Order, ({ weight }: { readonly weight: number }) => weight);

const histogram = (bitmap: Bitmap): readonly Point[] => {
    const isEncoded = [bitmap.space, bitmap.space.base].every((space) => space instanceof RGBColorSpace);
    const channels = Bitmap.Channels.cases.Straight.make({});
    const { width, height, space, data } = isEncoded ? bitmap.arrange({ channels }) : bitmap.to(spaces.REC_2020, { channels });
    const scale = Bitmap.maxSample(data);
    const sums = new Float64Array(4 * LEVELS ** 3);
    const levelOf = (value: number) => (value >= 1 ? LEVELS - 1 : Math.floor(Math.max(value, 0) * LEVELS));
    data.keys()
        .take(width * height)
        .forEach((pixel) => {
            const base = 4 * pixel;
            const red = (data[base] ?? 0) / scale;
            const green = (data[base + 1] ?? 0) / scale;
            const blue = (data[base + 2] ?? 0) / scale;
            const alpha = (data[base + 3] ?? 0) / scale;
            const cell = 4 * ((levelOf(red) * LEVELS + levelOf(green)) * LEVELS + levelOf(blue));
            sums[cell] = (sums[cell] ?? 0) + red * alpha;
            sums[cell + 1] = (sums[cell + 1] ?? 0) + green * alpha;
            sums[cell + 2] = (sums[cell + 2] ?? 0) + blue * alpha;
            sums[cell + 3] = (sums[cell + 3] ?? 0) + alpha;
        });
    return Array.makeBy(LEVELS ** 3, (cell) => cell).flatMap((cell) => {
        const [red = 0, green = 0, blue = 0, weight = 0] = sums.subarray(4 * cell, 4 * cell + 4);
        return weight > 0 ? [{ weight, lab: Color.convert([red / weight, green / weight, blue / weight], space, spaces.OKLab) }] : [];
    });
};

const chooseSeeds = (points: Array.NonEmptyReadonlyArray<Point>, count: number): Array.NonEmptyReadonlyArray<number[]> => {
    const { lab } = Array.max(points, BY_WEIGHT);
    const others = Array.unfold({ seedCount: 1, last: lab, distances: new Float64Array(points.length).fill(Number.Number.POSITIVE_INFINITY) }, ({ seedCount, last, distances }) => {
        const nearest = Array.map(points, (point, index) => ({ ...point, distance: Math.min(distances[index] ?? 0, deltaEOK(point.lab, last)) }));
        const farthest = nearest.reduce((best, point) => (point.weight * point.distance ** 2 > best.weight * best.distance ** 2 ? point : best));
        return Option.map(
            Option.liftPredicate(farthest, ({ distance }) => seedCount < count && distance > Color.jnd),
            (seed) => [seed.lab, { seedCount: seedCount + 1, last: seed.lab, distances: Float64Array.from(nearest, ({ distance }) => distance) }] as const,
        );
    });
    return [lab, ...others];
};

const cluster = (points: readonly Point[], centroids: Array.NonEmptyReadonlyArray<number[]>, previousInertia = Number.Number.POSITIVE_INFINITY): Array.NonEmptyReadonlyArray<Point> => {
    const sums = new Float64Array(5 * centroids.length);
    points.forEach(({ weight, lab }) => {
        const [l = 0, a = 0, b = 0] = lab;
        const distances = Array.map(centroids, (centroid) => deltaEOK(lab, centroid));
        const distance = Array.min(distances, Number.Order);
        const cell = 5 * distances.indexOf(distance);
        [distance ** 2, 1, l, a, b].forEach((term, slot) => {
            sums[cell + slot] = (sums[cell + slot] ?? 0) + weight * term;
        });
    });
    const clusters = Array.map(centroids, (centroid, index) => {
        const [squared = 0, weight = 0, ...totals] = sums.subarray(5 * index, 5 * index + 5);
        return { squared, weight, lab: weight > 0 ? totals.map((total) => total / weight) : centroid };
    });
    const inertia = Number.sumAll(clusters.map(Struct.get('squared')));
    return inertia < previousInertia ? cluster(points, Array.map(clusters, Struct.get('lab')), inertia) : clusters;
};

const dominantColors = (bitmap: Bitmap, { count = 5 }: { readonly count?: number | undefined } = {}): Result.Result<Array.NonEmptyReadonlyArray<{ readonly color: Color; readonly share: number }>, ColorError> =>
    Array.match(histogram(bitmap), {
        onEmpty: () => Result.fail(ColorError.of({ _tag: 'Range', expected: 1, received: 0 }, 'pixels')),
        onNonEmpty: (points) => {
            const total = points.reduce((sum, { weight }) => sum + weight, 0);
            const toShare = ({ weight, lab: [l = 0, a = 0, b = 0] }: Point) => ({ color: Color.of(spaces.OKLab, [l, a, b]), share: weight / total });
            const [heaviest, ...others] = Array.sort(cluster(points, chooseSeeds(points, count)), Order.flip(BY_WEIGHT));
            return Result.succeed([toShare(heaviest), ...others.filter(({ weight }) => weight > 0).map(toShare)] as const);
        },
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { dominantColors };
