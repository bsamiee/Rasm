using System.Numerics;
using MathNet.Numerics.LinearAlgebra;
using MathNet.Numerics.LinearAlgebra.Factorization;

namespace Rasm.Imaging.Color.Calibration;

// --- [MODELS] --------------------------------------------------------------------------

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
           let transform = Matrix4x4.Create(Row(solved, 0), Row(solved, 1), Row(solved, 2), Vector4.UnitW)
           let neutrals = (Source: Neutral(source), Target: Neutral(target))
           let exposure = neutrals.Target / neutrals.Source
           select new ChartFit(new(transform, 0f), decomposed.ConditionNumber,
               neutrals.Source > 0f && neutrals.Target > 0f && float.IsNormal(exposure)
                   ? new ChartTransform(Matrix4x4.CreateScale(1f / exposure) * transform, float.Log2(exposure))
                   : Fault.Of(ImagingReason.Range, neutrals));

    private static Vector4 Row(Matrix<double> matrix, int row) => new((float)matrix[row, 0], (float)matrix[row, 1], (float)matrix[row, 2], 0f);

    private static Matrix<double> Rows(ChartSamples samples) => Matrix<double>.Build.Dense(samples.Patches.Count, 3, (row, channel) => samples.Patches[row][channel]);

    private static float Neutral(ChartSamples samples) => Vector3.Dot(samples.Gamut.Luminance, samples.Patches[samples.Chart.Neutral]);
}
