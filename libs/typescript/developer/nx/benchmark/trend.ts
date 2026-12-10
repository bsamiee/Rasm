import { Boolean, Number, Option } from 'effect';
import { linearRegression, linearRegressionLine, mean, medianSorted, numericSort, rSquared } from 'simple-statistics';

// --- [OPERATIONS] ----------------------------------------------------------------------

const trend = (series: readonly number[]) => {
    const points = series.flatMap((y, index): readonly [number, number][] => (globalThis.Number.isFinite(y) ? [[index, y + 0]] : []));
    return Boolean.match(points.length < 2, {
        onTrue: () => ({ slope: 0, intercept: points[0]?.[1] ?? 0, rSquared: 0, theilSenSlope: 0 }),
        onFalse: () => {
            const fit = linearRegression(points);
            const finiteSlope = globalThis.Number.isFinite(fit.m);
            const rawR2 = finiteSlope ? rSquared(points, linearRegressionLine(fit)) : 0;
            const slopes = points.flatMap(([xi, yi], i) => points.slice(i + 1).map(([xj, yj]) => (yj - yi) / (xj - xi)));
            return {
                slope: finiteSlope ? fit.m + 0 : 0,
                intercept: globalThis.Number.isFinite(fit.b) ? fit.b + 0 : mean(points.map(([, y]) => y)),
                rSquared: Option.liftPredicate(rawR2, globalThis.Number.isFinite).pipe(
                    Option.match({
                        onNone: () => (finiteSlope ? 1 : 0),
                        onSome: (value) => Number.clamp(value, { minimum: 0, maximum: 1 }),
                    }),
                ),
                theilSenSlope: medianSorted(numericSort(slopes)) + 0,
            };
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { trend };
