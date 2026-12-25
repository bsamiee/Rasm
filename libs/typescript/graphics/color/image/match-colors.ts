import { spaces } from 'colorjs.io/fn';
import { Number, Result } from 'effect';
import { EigenvalueDecomposition, Matrix } from 'ml-matrix';
import { ColorError } from '#/errors';
import { Grade } from '#/image/grade';
import { Raster } from '#/image/raster';

// --- [VALUES] --------------------------------------------------------------------------

const LEAST_SPREAD = 1 / Raster.maxSample(new Uint8Array());

// --- [OPERATIONS] ----------------------------------------------------------------------

const distribution = (raster: Raster) => {
    const seen = raster.toPlain().flatMap(({ space, coords, alpha }) => {
        const weight = alpha ?? 0;
        return weight > 0 ? [{ weight, lab: space.to(spaces.OKLab, coords).map((coord) => coord ?? 0) }] : [];
    });
    const total = Number.sumAll(seen.map(({ weight }) => weight));
    const mean = [0, 1, 2].map((axis) => Number.sumAll(seen.map(({ weight, lab }) => weight * (lab[axis] ?? 0))) / total);
    const apart = () => new Matrix(seen.map(({ weight, lab }) => lab.map((coord, axis) => (coord - (mean[axis] ?? 0)) * Math.sqrt(weight / total))));
    return total > 0 ? Result.succeed({ mean: Matrix.columnVector(mean), covariance: apart().transpose().mmul(apart()) }) : Result.fail(ColorError.of({ _tag: 'Range', expected: 1, received: 0 }, 'pixels'));
};

const powered = (symmetric: Matrix, exponent: number, least = 0): Matrix => {
    const { realEigenvalues, eigenvectorMatrix } = new EigenvalueDecomposition(symmetric, { assumeSymmetric: true });
    return eigenvectorMatrix.mmul(Matrix.diag(realEigenvalues.map((value) => Number.max(value, least) ** exponent))).mmul(eigenvectorMatrix.transpose());
};

const matchColors = (source: Raster, reference: Raster): Result.Result<Grade, ColorError> =>
    Result.map(Result.all([distribution(source), distribution(reference)]), ([from, to]) => {
        const spread = powered(from.covariance, 0.5, LEAST_SPREAD ** 2);
        const flat = powered(from.covariance, -0.5, LEAST_SPREAD ** 2);
        const turn = flat.mmul(powered(spread.mmul(to.covariance).mmul(spread), 0.5)).mmul(flat);
        const offset = Matrix.sub(to.mean, turn.mmul(from.mean));
        const row = (index: number) => [turn.get(index, 0), turn.get(index, 1), turn.get(index, 2)] as const;
        return Grade.make({ steps: [Grade.Step.cases.Matrix.make({ space: spaces.OKLab, rows: [row(0), row(1), row(2)], offset: [offset.get(0, 0), offset.get(1, 0), offset.get(2, 0)] })] });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { matchColors };
