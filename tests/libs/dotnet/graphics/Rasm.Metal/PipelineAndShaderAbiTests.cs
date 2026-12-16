using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using TinyEXR;
using UnitsNet;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[TestClass]
[OSCondition(OperatingSystems.OSX)]
public sealed class PipelineAndShaderAbiTests(TestContext context) {

    // --- [COLOR_TRANSFORMS]

    [TestMethod]
    public void StitchedColorTransformsRoundTripInversesAndLutsMatchAnalyticOracles() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        Vector4[] input = [
            new(0.18f, 0.36f, 0.72f, 1f),
            new(0.5f, 0.25f, 0.125f, 1f),
            new(0.8f, 0.6f, 0.4f, 1f),
            new(0.02f, 0.05f, 0.1f, 1f),
        ];

        ColorTransform[] invertible = [
            new ColorTransform.Affine(Matrix4x4.CreateScale(1.5f, 0.75f, 2f) with { Translation = new(0.1f, -0.05f, 0.02f) }),
            new ColorTransform.Range(Some((0f, 0.1f)), Some((1f, 0.9f)), Clamps: false),
            new ColorTransform.Log(LogCurve.Allocation(-6f, 6f, 0.01f)),
            new ColorTransform.Exponent(ExponentStyle.MonCurveFwd, new(2.4f), new(0.055f)),
            new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(1.2f, 0.9f, 1.1f), new(0.02f, -0.01f, 0.01f), new(1.1f), 0.9f),
            new ColorTransform.Transfer(Transfer.Gamma.Srgb),
            new ColorTransform.Transfer(Transfer.Pq.High),
            new ColorTransform.Transfer(Transfer.Hlg.High),
            new ColorTransform.Transfer(new Transfer.AcesCc()),
            new ColorTransform.Transfer(Transfer.Read("acescct").ThrowIfFail()),
            new ColorTransform.GamutCompression(GamutCompression.Reference),
        ];

        toSeq(invertible).Iter(forward => {
            ColorTransform roundTrip = ColorTransform.Of([forward, forward.Inverse().ThrowIfFail()]);
            PixelFrame rendered = PassEncoder.Rendered(new PixelPass.Point(PassEncoderTests.Data(input, extent).Opaque, roundTrip), extent).Run();
            Vector4[] actual = MemoryMarshal.Cast<float, Vector4>(rendered.Block).ToArray();
            toSeq(Enumerable.Range(0, input.Length)).Iter(i => {
                Assert.AreEqual(input[i].X, actual[i].X, 2e-3f, $"Failed roundtrip for {forward.GetType().Name} R[{i}]");
                Assert.AreEqual(input[i].Y, actual[i].Y, 2e-3f, $"Failed roundtrip for {forward.GetType().Name} G[{i}]");
                Assert.AreEqual(input[i].Z, actual[i].Z, 2e-3f, $"Failed roundtrip for {forward.GetType().Name} B[{i}]");
            });
        });

        Lut1D curve1d = Lut1D.From((float[])[0f, 0f, 0f, 0.25f, 0.5f, 0.75f, 1f, 1f, 1f], Vector3.Zero, Vector3.One).ThrowIfFail();
        ColorTransform.ChannelCurve forwardCurve = new(curve1d);
        PixelFrame curveRt = PassEncoder.Rendered(new PixelPass.Point(PassEncoderTests.Data(input, extent).Opaque, ColorTransform.Of([forwardCurve, forwardCurve.Inverse().ThrowIfFail()])), extent).Run();
        Assert.AreEqual(input[0].X, curveRt.View.Span[0, 0].X, 5e-3f);

        float[] cubeData = [.. Enumerable.Range(0, 8).SelectMany(static i => new float[] { 0.1f + 0.5f * (i & 1), 0.2f + 0.25f * ((i >> 1) & 1), 0.05f + 0.75f * ((i >> 2) & 1) })];
        Lut3D cube = Lut3D.From(2, cubeData, Vector3.Zero, Vector3.One).ThrowIfFail();
        Seq(LutInterpolation.Trilinear, LutInterpolation.Tetrahedral).Iter(interp => {
            PixelFrame lutOut = PassEncoder.Rendered(new PixelPass.Point(PassEncoderTests.Data(input, extent).Opaque, new ColorTransform.Cube(cube, interp)), extent).Run();
            Vector4[] actual = MemoryMarshal.Cast<float, Vector4>(lutOut.Block).ToArray();
            toSeq(input.Zip(actual)).Iter(static pair => {
                Assert.AreEqual(0.1f + 0.5f * pair.First.X, pair.Second.X, 1e-4f);
                Assert.AreEqual(0.2f + 0.25f * pair.First.Y, pair.Second.Y, 1e-4f);
                Assert.AreEqual(0.05f + 0.75f * pair.First.Z, pair.Second.Z, 1e-4f);
            });
        });
    }

    [TestMethod]
    public void GradeToneCompositeWarpAndProceduralPassesExecuteCleanlyOnGpu() {
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        Vector4[] input = [.. Enumerable.Range(0, 256).Select(static i => new Vector4(0.1f + i % 16 * 0.05f, 0.2f + i / 16 * 0.04f, 0.3f, 1f))];
        PixelPass data = PassEncoderTests.Data(input, extent).Opaque;

        Seq<ColorTransform> looks = [
            (GradingPrimary.Neutral(GradingStyle.Linear) with { Exposure = new(0f, 0f, 0f, 0.5f) }).Graded(GradingStyle.Linear, Gamut.StandardRgb).IfNone(static () => throw new AssertFailedException("Expected non-neutral exposure transform")),
            new ColorTransform.ToneCurve(new ToneCurveShape.Reinhard(), 0.5f),
            new ColorTransform.PbrNeutral(),
            new ColorTransform.NegativeDesaturation(),
            new ColorTransform.Eetf(Luminance.FromNits(4000d), Luminance.FromNits(1000d), 0f, 0.5f, Transfer.Pq.High),
            FilmStock.Default.Developed().ThrowIfFail().Formed(new(Gamut.StandardRgb, new Transfer.Linear()), new(Gamut.StandardRgb, new Transfer.Linear())),
            new ColorTransform.Photoreceptor(0f, None, 0.5f, 0.5f, Gamut.StandardRgb),
        ];

        looks.Iter(step => {
            PixelFrame rendered = PassEncoder.Rendered(new PixelPass.Point(data, step), extent).Run();
            Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(rendered.View.Span[8, 8])));
        });

        PixelPass composited = BlendingMode.Multiply.Composite(data, data, 1f, []);
        PixelFrame mulOut = PassEncoder.Rendered(composited, extent).Run();
        Assert.AreEqual(input[0].X * input[0].X, mulOut.View.Span[0, 0].X, 1e-4f);

        PixelPass warped = new PixelPass.Warped(data, [new WarpSample(new CoordinateMap.Planar(Matrix3x2.Identity, Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp)), Vector4.One)]);
        PixelFrame warpOut = PassEncoder.Rendered(warped, extent).Run();
        Assert.AreEqual(input[17].X, warpOut.View.Span[1, 1].X, 1e-3f);

        PixelPass noise = new PixelPass.Generated(extent, new ProceduralField.Noise(NoiseSource.Default, Matrix3x2.Identity, 1.5d, new HashSeed(42, 0, 0)));
        PixelFrame noiseOut = PassEncoder.Rendered(noise, extent).Run();
        Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(noiseOut.View.Span[4, 4])));
    }

    // --- [VIEW_TRANSFORMS]

    [TestMethod]
    [DataRow(100d)]
    [DataRow(1000d)]
    [DataRow(10_000d)]
    public void AcesViewTransformPreservesNeutralMonotonicityAndRoundTripsInverse(double peakNits) {
        PixelExtent extent = PixelExtent.Validated(8, 1).ThrowIfFail();
        float[] exposures = [0f, 0.01f, 0.05f, 0.18f, 0.5f, 1.5f, 4f, 16f];
        Vector4[] source = [.. exposures.Select(static e => new Vector4(e, e, e, 1f))];
        DisplayDevice device = new(new ColorEncoding(Gamut.Rec2020, new Transfer.Linear()), Luminance.FromNits(peakNits), Gamut.Rec2020);
        ViewTransform aces = ViewTransform.Aces(device).ThrowIfFail();
        ColorEncoding acescg = new(Gamut.Acescg, new Transfer.Linear());
        ColorEncoding rec2020 = new(Gamut.Rec2020, new Transfer.Linear());
        ColorTransform forward = aces.Formed(acescg, rec2020);
        ColorTransform inverse = forward.Inverse().ThrowIfFail();

        PixelFrame rendered = PassEncoder.Rendered(new PixelPass.Point(PassEncoderTests.Data(source, extent).Opaque, forward), extent).Run();
        Vector4[] pixels = MemoryMarshal.Cast<float, Vector4>(rendered.Block).ToArray();
        Assert.AreEqual(0f, pixels[0].X, 1e-4f);
        toSeq(pixels).Iter(static pixel => {
            Assert.IsTrue(Vector3.AllWhereAllBitsSet(Vector3.IsFinite(pixel.AsVector3())));
            Assert.AreEqual(pixel.X, pixel.Y, 2e-3f);
            Assert.AreEqual(pixel.X, pixel.Z, 2e-3f);
            Assert.AreEqual(1f, pixel.W, 1e-4f);
        });
        toSeq(pixels.Zip(pixels.Skip(1))).Iter(static pair => Assert.IsGreaterThan(pair.First.X, pair.Second.X));

        PixelFrame inverted = PassEncoder.Rendered(new PixelPass.Point(PassEncoderTests.Data(pixels, extent).Opaque, inverse), extent).Run();
        Vector4[] recovered = MemoryMarshal.Cast<float, Vector4>(inverted.Block).ToArray();
        Assert.AreSequenceEqual(exposures[1..6], recovered[1..6].Select(static pixel => pixel.X), EqualityComparer<float>.Create(static (expected, actual) => expected.Equals(actual) || float.Abs(expected - actual) <= 0.02f * float.Max(1f, expected)));
    }

    // --- [SDF_OVERFLOW_AND_PROGRESS]

    [TestMethod]
    public void DeepDistanceFieldPostfixReturnsMetalReasonOverflowInsteadOfCrashingGpu() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        DistanceField leaf = new DistanceField.Box(new(0.25f, 0.25f), 0f);
        DistanceField commutative = Enumerable.Range(0, 80).Aggregate(leaf, (current, _) => new DistanceField.Union(leaf, current, 0.01f));
        Assert.IsTrue(PassEncoder.Rendered(new PixelPass.Generated(extent, new ProceduralField.Distance(commutative, Matrix3x2.Identity)), extent).RunSafe().IsSucc);

        DistanceField nonCommutative = Enumerable.Range(0, 80).Aggregate(leaf, (current, _) => new DistanceField.Difference(leaf, current, 0.01f));
        PixelPass sdf = new PixelPass.Generated(extent, new ProceduralField.Distance(nonCommutative, Matrix3x2.Identity));

        PassEncoderTests.AssertFailedReason(PassEncoder.Rendered(sdf, extent).RunSafe(), MetalReason.Overflow);
    }

    [TestMethod]
    public void EncodeReportsMonotonicSharedEventProgressThroughFinalStage() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        Vector4[] source = [.. Enumerable.Repeat(new Vector4(0.5f, 0.5f, 0.5f, 1f), 256)];
        using PassEncoder encoder = PassEncoder.For(device).Run();
        using IMTLTexture input = PassEncoderTests.Texture(device, extent, source);
        using IMTLTexture output = PassEncoderTests.Texture(device, extent, new Vector4[256]);
        PixelPass pass = new PixelPass.Filtered(
            new PixelPass.Point(new PixelPass.Frame(), new ColorTransform.Affine(Matrix4x4.CreateScale(2f))),
            new ImageFilter.Gaussian(2d, WrapMode.Clamp));

        Atom<Seq<double>> reports = Atom(Seq<double>());
        using ManualResetEventSlim done = new(initialState: false);
        IProgress<double> progress = new DirectProgress(value => {
            _ = reports.Swap(held => held.Add(value));
            if (value >= 1d - 1e-9d)
                done.Set();
        });

        using MPSCommandBuffer command = encoder.Encode(pass, new FrameTextures(input, output, []), Some(progress)).Run();
        command.Commit();
        command.WaitUntilCompleted();
        Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
        Assert.IsTrue(done.Wait(TimeSpan.FromSeconds(5), context.CancellationToken), "Expected MTLSharedEvent progress to reach 1.0");
        Seq<double> snapshot = reports.Value;
        Assert.IsFalse(snapshot.IsEmpty);
        Assert.IsTrue(Enumerable.Range(0, snapshot.Count - 1).All(i => snapshot[i + 1] > snapshot[i]), "Expected strictly monotonic progress");
        Assert.AreEqual(1d, snapshot[^1], 1e-6d);
    }

    // --- [FIXTURES]

    private sealed class DirectProgress(Action<double> onReport) : IProgress<double> {
        public void Report(double value) => onReport(value);
    }
}
