using System.Numerics;
using MathNet.Numerics.LinearAlgebra;
using MathNet.Numerics.LinearAlgebra.Factorization;

namespace Rasm.Imaging.Color.Calibration;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ChartTransform(Matrix4x4 Matrix, float Stops) {
    public Fin<ChartTransform> Inverse
        => float.IsFinite(Stops)
            ? ColorTransform.Affine.Inverted(Matrix).Map(inverse => new ChartTransform(inverse, -Stops))
            : Fault.Of(ImagingReason.NoInverse, Stops);
}

public sealed record ChartFit {
    private ChartFit(ChartTransform transform, double condition, Fin<ChartTransform> normalized) => (Transform, Condition, Normalized) = (transform, condition, normalized);

    public ChartTransform Transform { get; }
    public double Condition { get; }
    public Fin<ChartTransform> Normalized { get; }

    public static Fin<ChartFit> Solve(ChartSamples source, ChartSamples target)
        => from _ in Fault.Unless(source.Chart == target.Chart, ImagingReason.Mismatch, (source.Chart, target.Chart))
           from enough in Fault.Unless(source.Patches.Count >= 3, ImagingReason.Degenerate, source.Patches.Count)
           let factored = Rows(source).QR(QRMethod.Thin)
           let rank = factored.R.Svd(computeVectors: false).Rank
           from determined in Fault.Unless(rank is 3, ImagingReason.Degenerate, rank)
           let solved = factored.Solve(Rows(target))
           let decomposed = solved.Svd(computeVectors: false)
           from full in Fault.Unless(decomposed.Rank is 3, ImagingReason.Degenerate, decomposed.Rank)
           from finite in Fault.Unless(solved.ForAll(static value => float.IsFinite((float)value)), ImagingReason.Range, decomposed.L2Norm)
           let neutrals = (Source: Neutral(source), Target: Neutral(target))
           let exposure = neutrals.Target / neutrals.Source
           select new ChartFit(new(TransformMatrix(solved, 1d), 0f), decomposed.ConditionNumber,
               neutrals.Source > 0d && neutrals.Target > 0d && double.IsNormal(exposure) && solved.ForAll(value => float.IsFinite((float)(value / exposure)))
                   ? new ChartTransform(TransformMatrix(solved, exposure), (float)double.Log2(exposure))
                   : Fault.Of(ImagingReason.Range, neutrals));

    private static Matrix4x4 TransformMatrix(Matrix<double> matrix, double exposure) {
        return Matrix4x4.Create(Row(0), Row(1), Row(2), Vector4.UnitW);

        Vector4 Row(int row) => new((float)(matrix[row, 0] / exposure), (float)(matrix[row, 1] / exposure), (float)(matrix[row, 2] / exposure), 0f);
    }

    private static Matrix<double> Rows(ChartSamples samples) => Matrix<double>.Build.Dense(samples.Patches.Count, 3, (row, channel) => samples.Patches[row][channel]);

    private static double Neutral(ChartSamples samples) {
        Vector3 luma = samples.Gamut.Luminance;
        Vector3 patch = samples.Patches[samples.Chart.Neutral];
        return (double)luma.X * patch.X + (double)luma.Y * patch.Y + (double)luma.Z * patch.Z;
    }
}
