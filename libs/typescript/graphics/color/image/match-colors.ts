import { spaces } from 'colorjs.io/fn';
import { Number, Result } from 'effect';
import { EigenvalueDecomposition, Matrix, inverse } from 'ml-matrix';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import { Bitmap } from '#/image/bitmap';
import { Grade } from '#/image/grade';

// --- [VALUES] --------------------------------------------------------------------------

const STEP = 1 / 0xff;

const SAMPLE_COUNT = Math.ceil((0.5 / STEP) ** 2);

const GOLDEN = (Math.sqrt(5) - 1) / 2;

// --- [OPERATIONS] ----------------------------------------------------------------------

const sampleVisible = (bitmap: Bitmap): Result.Result<Bitmap, ColorError> => {
    const { width, height, data } = bitmap;
    const order: readonly string[] = bitmap.channels.order;
    const alpha = order.indexOf('a');
    const visible = new Uint32Array(width * height).map((_, pixel) => pixel).filter((pixel) => alpha === -1 || (data[pixel * order.length + alpha] ?? 0) > 0);
    const count = Number.min(visible.length, SAMPLE_COUNT);
    const sampleAt = (index: number) => {
        const step = Math.floor(index / order.length);
        const pixel = visible[count === visible.length ? step : Math.floor(((step * GOLDEN) % 1) * visible.length)] ?? 0;
        return data[pixel * order.length + (index % order.length)] ?? 0;
    };
    return count === 0 ? Result.fail(ColorError.of({ _tag: 'Range', expected: 1, received: 0 }, 'pixels')) : Result.succeed(Bitmap.make({ ...bitmap, width: count, height: 1, data: data.slice(0, count * order.length).map((_, index) => sampleAt(index)) }));
};

const distribution = (bitmap: Bitmap) =>
    Result.map(sampleVisible(bitmap), (picture) => {
        const samples = picture.toPlain().map(({ space, coords, alpha }) => ({ weight: alpha ?? 0, lab: Color.convert(coords, space, spaces.OKLab) }));
        const total = Number.sumAll(samples.map(({ weight }) => weight));
        const mean = [0, 1, 2].map((axis) => Number.sumAll(samples.map(({ weight, lab }) => weight * (lab[axis] ?? 0))) / total);
        const deviations = new Matrix(samples.map(({ weight, lab }) => lab.map((coord, axis) => (coord - (mean[axis] ?? 0)) * Math.sqrt(weight / total))));
        return { mean: Matrix.columnVector(mean), covariance: deviations.transpose().mmul(deviations) };
    });

const squareRootOf = (symmetric: Matrix, minimum = 0): Matrix => {
    const { realEigenvalues, eigenvectorMatrix } = new EigenvalueDecomposition(symmetric, { assumeSymmetric: true });
    return eigenvectorMatrix.mmul(Matrix.diag(realEigenvalues.map((value) => Math.sqrt(Number.max(value, minimum))))).mmul(eigenvectorMatrix.transpose());
};

const matchColors = (source: Bitmap, reference: Bitmap): Result.Result<Grade, ColorError> =>
    Result.map(Result.all([distribution(source), distribution(reference)]), ([from, to]) => {
        const spread = squareRootOf(from.covariance, STEP ** 2);
        const inverseRoot = inverse(spread);
        const transportMatrix = inverseRoot.mmul(squareRootOf(spread.mmul(to.covariance).mmul(spread))).mmul(inverseRoot);
        const offset = Matrix.sub(to.mean, transportMatrix.mmul(from.mean));
        const row = (index: number) => [transportMatrix.get(index, 0), transportMatrix.get(index, 1), transportMatrix.get(index, 2)] as const;
        return Grade.make({ steps: [Grade.Step.cases.Matrix.make({ space: spaces.OKLab, rows: [row(0), row(1), row(2)], offset: [offset.get(0, 0), offset.get(1, 0), offset.get(2, 0)] })] });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { matchColors };
