using System.Buffers.Binary;
using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Testing;
using SixLabors.ImageSharp.Metadata.Profiles.Cicp;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(ImageProbeGroup.Name)]
public sealed class TransferAndEncodingTests(ImageProbeFixture probe) {
    private static readonly JsonSerializerOptions s_json = new(JsonSerializerDefaults.Web) {
        RespectNullableAnnotations = true,
        RespectRequiredConstructorParameters = true,
    };

    // --- [TRANSFERS]

    [Fact]
    public void AllBuiltInAndParametricTransfersRoundTripTextJsonAndInvert() {
        Seq<Transfer> cases = [
            new Transfer.Linear(),
            Transfer.Gamma.Srgb,
            Transfer.Gamma.Rec1886,
            Transfer.Gamma.Rec709,
            Transfer.Gamma.Of(2.2f).ThrowIfFail(),
            Transfer.Gamma.Of(2.6f, 0.05f).ThrowIfFail(),
            Transfer.Pq.High,
            Transfer.Pq.Of(new DynamicRange(203d, 4000d, 0d)).ThrowIfFail(),
            Transfer.Hlg.High,
            Transfer.Hlg.Of(new DynamicRange(100d, 1000d, 0d)).ThrowIfFail(),
            new Transfer.AcesCc(),
            .. Transfer.Log.Known,
        ];

        Assert.NotEmpty(Transfer.Log.Known);
        Assert.All(cases, static transfer => {
            string token = transfer.ToValue();
            Assert.Equal(transfer, Transfer.Read(token).ThrowIfFail());
            Assert.Equal(transfer, JsonSerializer.Deserialize<Transfer>(JsonSerializer.Serialize(transfer, s_json), s_json));
            Assert.Equal(transfer.Decode, transfer.Encode.Inverse().ThrowIfFail());
        });

        _ = Expect.FailedReason(Transfer.Gamma.Of(0f), ImagingReason.Range);
        _ = Expect.FailedReason(Transfer.Gamma.Of(1f, 0.055f), ImagingReason.Range);
        _ = Expect.FailedReason(Transfer.Gamma.Of(2.2f, -0.1f), ImagingReason.Range);
        _ = Expect.FailedReason(Transfer.Gamma.Of(float.NaN), ImagingReason.Range);
        _ = Expect.FailedReason(Transfer.Pq.Of(new DynamicRange(0d, 1000d, 0d)), ImagingReason.Range);
        _ = Expect.FailedReason(Transfer.Hlg.Of(new DynamicRange(100d, double.PositiveInfinity, 0d)), ImagingReason.Range);
        _ = Expect.FailedReason(Transfer.Read("unknown-curve"), ImagingReason.Missing);
        _ = Expect.FailedReason(Transfer.Read("gamma:notanumber"), ImagingReason.Malformed);
    }

    // --- [CICP]

    [Fact]
    public void CicpProfilesRoundTripSupportedEncodingsAndRejectUnsupportedMatrixOrRange() {
        Seq<ColorEncoding> roundTrip = [
            new(Gamut.StandardRgb, new Transfer.Linear()),
            new(Gamut.StandardRgb, Transfer.Gamma.Srgb),
            new(Gamut.DisplayP3, Transfer.Gamma.Srgb),
            new(Gamut.Rec2020, Transfer.Pq.High),
            new(Gamut.Rec2020, Transfer.Hlg.High),
            new(Gamut.StandardRgb, Transfer.Log.Log100),
            new(Gamut.StandardRgb, Transfer.Log.Log100Sqrt),
        ];

        Assert.All(roundTrip, static encoding => {
            CicpProfile cicp = encoding.Cicp.Match(Some: identity, None: static () => throw new InvalidOperationException("Expected CICP profile"));
            Assert.Equal(encoding, ColorEncoding.Of(cicp).ThrowIfFail());
        });

        Assert.True(new ColorEncoding(Gamut.Acescg, Transfer.Gamma.Srgb).Cicp.IsNone);
        Assert.True(new ColorEncoding(Gamut.StandardRgb, new Transfer.AcesCc()).Cicp.IsNone);

        _ = Expect.FailedReason(ColorEncoding.Of(new CicpProfile {
            ColorPrimaries = CicpColorPrimaries.ItuRBt709_6,
            TransferCharacteristics = CicpTransferCharacteristics.Iec61966_2_1,
            MatrixCoefficients = CicpMatrixCoefficients.ItuRBt709_6,
            FullRange = true,
        }), ImagingReason.Unsupported);
        _ = Expect.FailedReason(ColorEncoding.Of(new CicpProfile {
            ColorPrimaries = CicpColorPrimaries.ItuRBt709_6,
            TransferCharacteristics = CicpTransferCharacteristics.Iec61966_2_1,
            MatrixCoefficients = CicpMatrixCoefficients.Identity,
            FullRange = false,
        }), ImagingReason.Unsupported);
    }

    // --- [ICC]

    [Fact]
    public async Task IccProfilesValidateInLittleCmsForLinearPureGammaAndParametricCurves() {
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        DateTimeOffset stamp = new(2026, 6, 15, 12, 30, 45, TimeSpan.Zero);
        ColorEncoding[] supported = [
            new(Gamut.StandardRgb, Transfer.Gamma.Srgb),
            new(Gamut.DisplayP3, new Transfer.Linear()),
            new(Gamut.Rec2020, Transfer.Gamma.Rec1886),
        ];

        foreach (ColorEncoding encoding in supported) {
            IccProfile profile = encoding.Icc(stamp).Match(Some: identity, None: static () => throw new InvalidOperationException("Expected ICC profile"));
            byte[] bytes = profile.ToByteArray();
            Assert.Equal(0x04400000u, BinaryPrimitives.ReadUInt32BigEndian(bytes.AsSpan(8, 4)));
            Assert.Equal("acsp"u8.ToArray(), bytes[36..40]);

            IccReport report = await probe.ReadIccAsync(bytes, cancellation);
            Assert.Equal("RGB", report.ColorSpace);
            Assert.Equal("XYZ", report.ConnectionSpace);
            Assert.Equal("No copyright", report.Copyright);
            Assert.Contains(encoding.Transfer.ToValue(), report.Description, StringComparison.Ordinal);
            Assert.Equal([0, 0, 0], report.ConvertedSamples[0]);
            Assert.Equal([255, 255, 255], report.ConvertedSamples[2]);
        }

        IccReport srgbReport = await probe.ReadIccAsync(new ColorEncoding(Gamut.StandardRgb, Transfer.Gamma.Srgb).Icc().Match(Some: static p => p.ToByteArray(), None: static () => []), cancellation);
        Assert.InRange(srgbReport.ConvertedSamples[1][0], 126, 130);
        Assert.InRange(srgbReport.ConvertedSamples[1][1], 126, 130);
        Assert.InRange(srgbReport.ConvertedSamples[1][2], 126, 130);

        Assert.True(new ColorEncoding(Gamut.Rec2020, Transfer.Pq.High).Icc().IsNone);
        Assert.True(new ColorEncoding(Gamut.Rec2020, Transfer.Hlg.High).Icc().IsNone);
        Assert.True(new ColorEncoding(Gamut.Acescg, new Transfer.AcesCc()).Icc().IsNone);
        Assert.True(new ColorEncoding(Gamut.Acescg, Transfer.Log.Known[0]).Icc().IsNone);
    }

    [Fact]
    public void IccRefusesS15Fixed16OverflowInsteadOfSilentlyCorruptingProfile() {
        Transfer.Gamma nearUnityOffset = Transfer.Gamma.Of(float.BitIncrement(1f), 0.055f).ThrowIfFail();
        Assert.True(new ColorEncoding(Gamut.StandardRgb, nearUnityOffset).Icc().IsNone);

        Transfer.Gamma hugePureGamma = Transfer.Gamma.Of(100_000f, 0f).ThrowIfFail();
        Assert.True(new ColorEncoding(Gamut.StandardRgb, hugePureGamma).Icc().IsNone);

        Fin<Transfer.Gamma> extremeJoint = Transfer.Gamma.Of(float.BitIncrement(1f), 1e35f);
        Assert.True(extremeJoint.Match(
            Succ: static gamma => new ColorEncoding(Gamut.StandardRgb, gamma).Icc().IsNone,
            Fail: static error => error.Filter<Fault<ImagingReason>>().Head is Fault<ImagingReason> fault && fault.Reason == Some(ImagingReason.Range)));
    }

    [Fact]
    public void ColorEncodingToSimplifiesIdentitySameGamutAndLuminanceScaledCrossGamut() {
        ColorEncoding srgb = new(Gamut.StandardRgb, Transfer.Gamma.Srgb);
        ColorEncoding linearSrgb = new(Gamut.StandardRgb, new Transfer.Linear());
        ColorEncoding hdrPq = new(Gamut.Rec2020, Transfer.Pq.Of(new DynamicRange(203d, 10000d, 0d)).ThrowIfFail());

        Assert.Empty(srgb.To(srgb).Steps);
        Assert.Single(srgb.To(linearSrgb).Steps);
        Seq<ColorTransform> crossSteps = srgb.To(hdrPq).Steps;
        Assert.Equal(3, crossSteps.Count);
        ColorTransform.Affine crossMatrix = Assert.IsType<ColorTransform.Affine>(crossSteps[1]);
        Assert.NotEqual(Matrix4x4.Identity, crossMatrix.Matrix);
    }
}
