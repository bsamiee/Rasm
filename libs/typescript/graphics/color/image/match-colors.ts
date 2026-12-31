import { spaces } from 'colorjs.io/fn';
import { Array, Number, Result } from 'effect';
import { EigenvalueDecomposition, Matrix, inverse } from 'ml-matrix';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import type { Bitmap } from '#/image/bitmap';
import { Grade } from '#/image/grade';

// --- [VALUES] --------------------------------------------------------------------------

const GOLDEN = (Math.sqrt(5) - 1) / 2;

// --- [OPERATIONS] ----------------------------------------------------------------------

const matchColors = (source: Bitmap, reference: Bitmap, { resolution = 1 / 0xff }: { readonly resolution?: number | undefined } = {}): Result.Result<Grade, ColorError> =>
    Result.map(Result.all([distribution(source, resolution), distribution(reference, resolution)]), ([from, to]) => {
        const spread = squareRootOf(from.covariance, Number.max(resolution ** 2, Number.Number.EPSILON));
        const inverseRoot = inverse(spread);
        const transportMatrix = inverseRoot.mmul(squareRootOf(spread.mmul(to.covariance).mmul(spread))).mmul(inverseRoot);
        const offset = Matrix.sub(to.mean, transportMatrix.mmul(from.mean));
        const row = (index: number) => [transportMatrix.get(index, 0), transportMatrix.get(index, 1), transportMatrix.get(index, 2)] as const;
        return Grade.make({ steps: [Grade.Step.cases.Matrix.make({ space: spaces.OKLab, rows: [row(0), row(1), row(2)], offset: [offset.get(0, 0), offset.get(1, 0), offset.get(2, 0)] })] });
    });

const distribution = (bitmap: Bitmap, resolution: number) => {
    const { width, height, data } = bitmap;
    const order: readonly string[] = bitmap.channels.order;
    const alpha = order.indexOf('a');
    const visible =
        alpha === -1
            ? undefined
            : Uint32Array.from(
                  data
                      .keys()
                      .take(width * height)
                      .filter((pixel) => (data[pixel * order.length + alpha] ?? 0) > 0),
              );
    const length = visible?.length ?? width * height;
    const count = Number.min(length, Math.ceil((0.5 / resolution) ** 2));
    return Result.map(
        Result.liftPredicate(
            count,
            (size) => size > 0,
            () => ColorError.of({ _tag: 'Range', expected: 1, received: 0 }, 'pixels'),
        ),
        (size) => {
            const pixels = Array.makeBy(size, (index) => {
                const pixel = size === length ? index : Math.floor(((index * GOLDEN) % 1) * length);
                return visible?.[pixel] ?? pixel;
            });
            const samples = bitmap.toPlain(pixels);
            const weights = samples.map(({ alpha: opacity }) => opacity ?? 0);
            const total = Number.sumAll(weights);
            const labs = new Matrix(samples.map(({ space, coords }) => Color.convert(coords, space, spaces.OKLab)));
            const mean = Matrix.rowVector(weights).mmul(labs).div(total);
            const deviations = labs.subRowVector(mean).mulColumnVector(weights.map((weight) => Math.sqrt(weight / total)));
            return { mean: mean.transpose(), covariance: deviations.transpose().mmul(deviations) };
        },
    );
};

const squareRootOf = (symmetric: Matrix, minimum = 0): Matrix => {
    const { realEigenvalues, eigenvectorMatrix } = new EigenvalueDecomposition(symmetric, { assumeSymmetric: true });
    return eigenvectorMatrix.mmul(Matrix.diag(realEigenvalues.map((value) => Math.sqrt(Number.max(value, minimum))))).mmul(eigenvectorMatrix.transpose());
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { matchColors };
