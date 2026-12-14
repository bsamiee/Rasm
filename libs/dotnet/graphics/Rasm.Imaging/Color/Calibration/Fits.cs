using System.Numerics;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using MathNet.Numerics.LinearAlgebra.Factorization;

namespace Rasm.Imaging.Color.Calibration;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ChartTransform(Matrix4x4 Matrix, float Stops) {
    public Fin<ChartTransform> Inverse => Matrix4x4.Invert(Matrix, out Matrix4x4 inverse) ? new ChartTransform(inverse, -Stops) : Fault.Of(ImagingReason.NoInverse, Matrix);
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
           let singular = factored.R.Svd(computeVectors: false).S
           let rank = singular.Count(value => value > source.Patches.Count * Precision.EpsilonOf(singular.Maximum()))
           from determined in Fault.Unless(rank is 3, ImagingReason.Degenerate, rank)
           let solved = factored.Solve(Rows(target))
           let decomposed = solved.Svd(computeVectors: false)
           from transform in Fault.Unless(decomposed.Rank is 3, ImagingReason.Degenerate, decomposed.Rank).Map(_ => new Matrix4x4(
               (float)solved[0, 0], (float)solved[0, 1], (float)solved[0, 2], 0f, (float)solved[1, 0], (float)solved[1, 1], (float)solved[1, 2], 0f, (float)solved[2, 0], (float)solved[2, 1], (float)solved[2, 2], 0f, 0f, 0f, 0f, 1f))
           let neutrals = (Source: Neutral(source), Target: Neutral(target))
           select new ChartFit(new(transform, 0f), decomposed.ConditionNumber, neutrals.Source > 0f && neutrals.Target > 0f
               ? new ChartTransform(Matrix4x4.CreateScale(neutrals.Source / neutrals.Target) * transform, float.Log2(neutrals.Target / neutrals.Source))
               : Fault.Of(ImagingReason.Range, neutrals));

    private static Matrix<double> Rows(ChartSamples samples) => Matrix<double>.Build.Dense(samples.Patches.Count, 3, (row, channel) => samples.Patches[row][channel]);

    private static float Neutral(ChartSamples samples) => Vector3.Dot(samples.Gamut.Luminance, samples.Patches[samples.Chart.Neutral]);
}
