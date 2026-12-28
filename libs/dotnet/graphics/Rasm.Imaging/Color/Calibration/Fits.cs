using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics.LinearAlgebra;
using MathNet.Numerics.LinearAlgebra.Factorization;

namespace Rasm.Imaging.Color.Calibration;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ChartFit {
    private ChartFit(ColorTransform.Affine transform, double condition, Fin<(ColorTransform.Affine Mix, float Stops)> normalized)
        => (Transform, Condition, Normalized) = (transform, condition, normalized);

    public ColorTransform.Affine Transform { get; }
    public double Condition { get; }

    [Description("The same transform as a change of exposure and the mix of channels that is left")]
    public Fin<(ColorTransform.Affine Mix, float Stops)> Normalized { get; }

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
           select new ChartFit(new(Scaled(solved, 1d)), decomposed.ConditionNumber,
               neutrals.Source > 0d && neutrals.Target > 0d && double.IsNormal(exposure) && solved.ForAll(value => float.IsFinite((float)(value / exposure)))
                   ? (new ColorTransform.Affine(Scaled(solved, exposure)), (float)double.Log2(exposure))
                   : Fault.Of(ImagingReason.Range, neutrals));

    private static Matrix4x4 Scaled(Matrix<double> matrix, double exposure) => Gamut.Homogeneous([.. matrix.ToColumnMajorArray().Select(value => (float)(value / exposure))], 3);

    private static Matrix<double> Rows(ChartSamples samples) => Matrix<double>.Build.Dense(samples.Patches.Count, 3, (row, channel) => samples.Patches[row][channel]);

    private static double Neutral(ChartSamples samples) {
        Vector3 luma = samples.Gamut.Luminance;
        Vector3 patch = samples.Patches[samples.Chart.Neutral];
        return (double)luma.X * patch.X + (double)luma.Y * patch.Y + (double)luma.Z * patch.Z;
    }
}
