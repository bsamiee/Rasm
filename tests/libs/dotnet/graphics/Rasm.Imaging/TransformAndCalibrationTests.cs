using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using TinyEXR;
using UnitsNet;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TransformAndCalibrationTests {

    // --- [LUTS_AND_INVERSION]

    [Fact]
    public void Lut1DAndCurveInversionHandleMonotonicFlatEndsAndRejectInvalidTables() {
        float[] rising = [0f, 0f, 1f, 0f, 0.25f, 0.75f, 0.5f, 0.5f, 0.5f, 1f, 1f, 0f, 1f, 1f, 0f];
        Lut1D table = Lut1D.From(rising, Vector3.Zero, Vector3.One).ThrowIfFail();
        Assert.Equal(5, table.Length);
        CurveInversion inversion = CurveInversion.Of(table).ThrowIfFail();
        Assert.Equal([new MonotonicSpan(Rising: true, 1, 3), new MonotonicSpan(Rising: true, 0, 3), new MonotonicSpan(Rising: false, 0, 3)], inversion.Channels);

        ColorTransform.ChannelCurve forward = new(table);
        ColorTransform.ChannelCurve reversed = Assert.IsType<ColorTransform.ChannelCurve>(forward.Inverse().ThrowIfFail());
        Assert.True(reversed.Inversion.IsSome);
        Assert.Equal(forward, reversed.Inverse().ThrowIfFail());

        Lut1D halfDomain = Lut1D.From(new float[3 * 65536], Vector3.Zero, Vector3.One, halfDomain: true).ThrowIfFail();
        _ = Expect.FailedReason(CurveInversion.Of(halfDomain), ImagingReason.Unsupported);
        _ = Expect.FailedReason(Lut1D.From(new float[3], Vector3.Zero, Vector3.One), ImagingReason.Miscounted);
        _ = Expect.FailedReason(Lut1D.From(new float[7], Vector3.Zero, Vector3.One), ImagingReason.Miscounted);
        _ = Expect.FailedReason(Lut1D.From((float[])[0f, 0f, 0f, float.NaN, 1f, 1f], Vector3.Zero, Vector3.One), ImagingReason.Range);
        _ = Expect.FailedReason(Lut1D.From((float[])[0f, 0f, 0f, 1f, 1f, 1f], Vector3.One, Vector3.Zero), ImagingReason.Degenerate);

        Lut1D flat = Lut1D.From((float[])[0.5f, 0.5f, 0.5f, 0.5f, 0.5f, 0.5f], Vector3.Zero, Vector3.One).ThrowIfFail();
        _ = Expect.FailedReason(CurveInversion.Of(flat), ImagingReason.NoInverse);

        Lut1D nonMonotonic = Lut1D.From((float[])[0f, 0f, 0f, 1f, 1f, 1f, 0.5f, 0.5f, 0.5f], Vector3.Zero, Vector3.One).ThrowIfFail();
        _ = Expect.FailedReason(CurveInversion.Of(nonMonotonic), ImagingReason.NoInverse);

        Lut3D cube = Lut3D.From(2, IdentityCube(2), Vector3.Zero, Vector3.One).ThrowIfFail();
        Assert.Equal(2, cube.Size);
        _ = Expect.FailedReason(Lut3D.From(1, new float[3], Vector3.Zero, Vector3.One), ImagingReason.Refused);
    }

    // --- [TRANSFORMS]

    [Fact]
    public void ColorTransformFlattensSequencesAndComputesExactInverses() {
        ColorTransform affine = new ColorTransform.Affine(Matrix4x4.CreateScale(2f, 0.5f, 4f) with { Translation = new(0.1f, -0.2f, 0.3f) });
        ColorTransform range = new ColorTransform.Range((0f, 0.1f), (1f, 0.9f), Clamps: false);
        ColorTransform log = new ColorTransform.Log(LogCurve.Allocation(-10f, 15f, 0f));
        ColorTransform exponent = new ColorTransform.Exponent(ExponentStyle.MonCurveFwd, new(2.4f), new(0.055f));
        ColorTransform cdl = new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(1.2f, 0.9f, 1.1f), new(0.02f, -0.01f, 0f), new(1.1f), 0.85f);
        ColorTransform compression = new ColorTransform.GamutCompression(GamutCompression.Reference);

        ColorTransform nested = ColorTransform.Of([ColorTransform.Of([affine, range]), ColorTransform.Of([log, exponent, cdl, compression])]);
        Assert.Equal(6, nested.Steps.Count);

        ColorTransform inverse = nested.Inverse().ThrowIfFail();
        Assert.Equal(6, inverse.Steps.Count);
        Assert.IsType<ColorTransform.GamutCompression>(inverse.Steps[0]);
        Assert.IsType<ColorTransform.Affine>(inverse.Steps[^1]);
        ColorTransform roundTripped = inverse.Inverse().ThrowIfFail();
        Assert.Equal(6, roundTripped.Steps.Count);

        _ = Expect.FailedReason(new ColorTransform.Affine(new Matrix4x4(0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 1f)).Inverse(), ImagingReason.NoInverse);
        _ = Expect.FailedReason(new ColorTransform.Range((0.5f, 0f), (0.5f, 1f)).Inverse(), ImagingReason.NoInverse);
        _ = Expect.FailedReason(new ColorTransform.Range((0f, 0.5f), (1f, 0.5f)).Inverse(), ImagingReason.NoInverse);
        _ = Expect.FailedReason(new ColorTransform.PbrNeutral().Inverse(), ImagingReason.NoInverse);

        LutSpace rational = LutSpace.Rational(Gamut.StandardRgb);
        Assert.Equal(2, rational.Into.Steps.Count);
        LutSpace agx = LutSpace.AgX(Lut3D.From(2, IdentityCube(2), Vector3.Zero, Vector3.One).ThrowIfFail());
        Assert.NotEmpty(agx.Into.Steps);
    }

    // --- [CALIBRATION]

    [Fact]
    public void ColorChartPlacementDetectsCleanMirroredSkewedAndOutOfFrameCharts() {
        Assert.Equal(24, ColorChart.ColorCheckerClassic.D50.Count);
        Assert.Equal(4, ColorChart.ColorCheckerClassic.Rows);
        Assert.Equal(24, ColorChart.SpyderCheckr24.D50.Count);
        _ = Expect.FailedReason(ColorChart.Validated(5, 0, ColorChart.ColorCheckerClassic.D50), ImagingReason.Degenerate);
        _ = Expect.FailedReason(ColorChart.Validated(6, 24, ColorChart.ColorCheckerClassic.D50), ImagingReason.Degenerate);
        _ = Expect.FailedReason(ColorChart.Validated(1, 0, [new(float.NaN, 0f, 0f)]), ImagingReason.Range);

        PixelExtent frame = PixelExtent.Validated(1920, 1080).ThrowIfFail();
        ChartPlacement.Flat centered = ChartPlacement.Flat.Centered(ColorChart.ColorCheckerClassic, new RectangleF(0f, 0f, 1920f, 1080f), 0.25f, 0.5f).ThrowIfFail();
        Assert.Equal(24, centered.Footprints.Count);
        Assert.Empty(centered.Findings(frame, Angle.FromDegrees(5d)));

        FrameQuad mirrored = FrameQuad.Validated(new(600f, 100f), new(200f, 100f), new(200f, 400f), new(600f, 400f)).ThrowIfFail();
        Assert.Contains(new ChartFinding.Reversed(), ChartPlacement.Flat.Validated(ColorChart.ColorCheckerClassic, mirrored, 0.5f).ThrowIfFail().Findings(frame, Angle.FromDegrees(5d)));

        FrameQuad skewed = FrameQuad.Validated(new(200f, 100f), new(700f, 100f), new(850f, 400f), new(200f, 400f)).ThrowIfFail();
        Assert.Contains(ChartPlacement.Flat.Validated(ColorChart.ColorCheckerClassic, skewed, 0.5f).ThrowIfFail().Findings(frame, Angle.FromDegrees(5d)), static f => f is ChartFinding.Distorted);

        FrameQuad outside = FrameQuad.Validated(new(-100f, 100f), new(500f, 100f), new(500f, 400f), new(-100f, 400f)).ThrowIfFail();
        Assert.Contains(ChartPlacement.Flat.Validated(ColorChart.ColorCheckerClassic, outside, 0.5f).ThrowIfFail().Findings(frame, Angle.FromDegrees(5d)), static f => f is ChartFinding.PatchesOutside { Patches.IsEmpty: false });
    }

    [Fact]
    public void ChartFitRecoversKnownLinearTransformAndExposureStopsAndRejectsRankDeficientInput() {
        ChartSamples target = ChartSamples.Reference(ColorChart.ColorCheckerClassic, Gamut.StandardRgb);
        Matrix4x4 groundTruth = new(
            1.2f, 0.08f, -0.03f, 0f,
            -0.05f, 0.92f, 0.04f, 0f,
            0.02f, -0.06f, 1.15f, 0f,
            0f, 0f, 0f, 1f);
        Assert.True(Matrix4x4.Invert(groundTruth, out Matrix4x4 inverse));
        ChartSamples source = ChartSamples.Validated(ColorChart.ColorCheckerClassic, Gamut.StandardRgb, target.Patches.Map(patch => Vector3.Transform(patch, inverse) * 0.5f)).ThrowIfFail();

        ChartFit fit = ChartFit.Solve(source, target).ThrowIfFail();
        for (int row = 0; row < 3; row++)
            for (int col = 0; col < 3; col++)
                Assert.Equal(groundTruth[row, col] * 2f, fit.Transform.Matrix[row, col], 1e-4f);

        ChartTransform normalized = fit.Normalized.ThrowIfFail();
        Assert.Equal(1f, normalized.Stops, 0.15f);
        ChartTransform back = normalized.Inverse.ThrowIfFail();
        Assert.Equal(-normalized.Stops, back.Stops, 1e-5f);
        Assert.Equal(Matrix4x4.Identity.M11, (normalized.Matrix * back.Matrix).M11, 1e-4f);

        ChartSamples degenerate = ChartSamples.Validated(ColorChart.ColorCheckerClassic, Gamut.StandardRgb, target.Patches.Map(static p => new Vector3(p.X, p.X, p.X))).ThrowIfFail();
        _ = Expect.FailedReason(ChartFit.Solve(degenerate, target), ImagingReason.Degenerate);
        _ = Expect.FailedReason(ChartFit.Solve(source, ChartSamples.Reference(ColorChart.SpyderCheckr24, Gamut.StandardRgb)), ImagingReason.Mismatch);
    }

    // --- [FIXTURES]

    private static float[] IdentityCube(int edge) =>
        [.. Enumerable.Range(0, edge * edge * edge).SelectMany(i => new[] { i % edge / (float)(edge - 1), i / edge % edge / (float)(edge - 1), i / (edge * edge) / (float)(edge - 1) })];
}
