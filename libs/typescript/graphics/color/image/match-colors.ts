import { spaces } from 'colorjs.io/fn';
import { Number, Result } from 'effect';
import { EigenvalueDecomposition, Matrix, inverse } from 'ml-matrix';
import { ColorError } from '#/errors';
import { Grade } from '#/image/grade';
import { Raster } from '#/image/raster';

// --- [VALUES] --------------------------------------------------------------------------

const STEP = 1 / 0xff;

const ENOUGH = Math.ceil((0.5 / STEP) ** 2);

const GOLDEN = (Math.sqrt(5) - 1) / 2;

// --- [OPERATIONS] ----------------------------------------------------------------------

const sampled = (raster: Raster): Result.Result<Raster, ColorError> => {
    const { width, height, data } = raster;
    const order: readonly string[] = raster.channels.order;
    const alpha = order.indexOf('a');
    const visible = new Uint32Array(width * height).map((_, pixel) => pixel).filter((pixel) => alpha === -1 || (data[pixel * order.length + alpha] ?? 0) > 0);
    const count = Number.min(visible.length, ENOUGH);
    const sampleAt = (index: number) => {
        const step = Math.floor(index / order.length);
        const pixel = visible[count === visible.length ? step : Math.floor(((step * GOLDEN) % 1) * visible.length)] ?? 0;
        return data[pixel * order.length + (index % order.length)] ?? 0;
    };
    return count === 0 ? Result.fail(ColorError.of({ _tag: 'Range', expected: 1, received: 0 }, 'pixels')) : Result.succeed(Raster.make({ ...raster, width: count, height: 1, data: data.slice(0, count * order.length).map((_, index) => sampleAt(index)) }));
};

const distribution = (raster: Raster) =>
    Result.map(sampled(raster), (picture) => {
        const seen = picture.toPlain().map(({ space, coords, alpha }) => ({ weight: alpha ?? 0, lab: space.to(spaces.OKLab, coords).map((coord) => coord ?? 0) }));
        const total = Number.sumAll(seen.map(({ weight }) => weight));
        const mean = [0, 1, 2].map((axis) => Number.sumAll(seen.map(({ weight, lab }) => weight * (lab[axis] ?? 0))) / total);
        const apart = new Matrix(seen.map(({ weight, lab }) => lab.map((coord, axis) => (coord - (mean[axis] ?? 0)) * Math.sqrt(weight / total))));
        return { mean: Matrix.columnVector(mean), covariance: apart.transpose().mmul(apart) };
    });

const rooted = (symmetric: Matrix, least = 0): Matrix => {
    const { realEigenvalues, eigenvectorMatrix } = new EigenvalueDecomposition(symmetric, { assumeSymmetric: true });
    return eigenvectorMatrix.mmul(Matrix.diag(realEigenvalues.map((value) => Math.sqrt(Number.max(value, least))))).mmul(eigenvectorMatrix.transpose());
};

const matchColors = (source: Raster, reference: Raster): Result.Result<Grade, ColorError> =>
    Result.map(Result.all([distribution(source), distribution(reference)]), ([from, to]) => {
        const spread = rooted(from.covariance, STEP ** 2);
        const flat = inverse(spread);
        const turn = flat.mmul(rooted(spread.mmul(to.covariance).mmul(spread))).mmul(flat);
        const offset = Matrix.sub(to.mean, turn.mmul(from.mean));
        const row = (index: number) => [turn.get(index, 0), turn.get(index, 1), turn.get(index, 2)] as const;
        return Grade.make({ steps: [Grade.Step.cases.Matrix.make({ space: spaces.OKLab, rows: [row(0), row(1), row(2)], offset: [offset.get(0, 0), offset.get(1, 0), offset.get(2, 0)] })] });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { matchColors };
