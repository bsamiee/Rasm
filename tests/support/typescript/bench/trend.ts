import { Sample } from '@rasm/nx/benchmark/sample';

// --- [OPERATIONS] ----------------------------------------------------------------------

const trend = (series: readonly number[]): number => {
    const points = series.flatMap((y, x) => (Number.isFinite(y) ? [{ x, y }] : []));
    return Sample.of(points.flatMap((from, index) => points.slice(index + 1).map((to) => (to.y - from.y) / (to.x - from.x)))).median;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { trend };
