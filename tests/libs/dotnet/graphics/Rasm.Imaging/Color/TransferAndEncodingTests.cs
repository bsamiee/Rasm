using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Testing;
using SixLabors.ImageSharp.Metadata.Profiles.Cicp;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests.Color;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<ImageProbeGroup>]
public sealed class TransferAndEncodingTests(ImageProbeFixture probe) {

    // --- [TRANSFERS]

    [Fact]
    public void StoredHdrTransfersKeepEveryLevelOfTheirDisplay() {
        DynamicRange display = new(203.5d, 4000d, 0.005d, 0.5d);
        Transfer.Pq pq = Assert.IsType<Transfer.Pq>(JsonSerializer.Deserialize<Transfer>(JsonSerializer.Serialize<Transfer>(Transfer.Pq.Of(display).ThrowIfFail())));
        Transfer.Hlg hlg = Assert.IsType<Transfer.Hlg>(JsonSerializer.Deserialize<Transfer>(JsonSerializer.Serialize<Transfer>(Transfer.Hlg.Of(display).ThrowIfFail())));

        Assert.All([pq.Range, hlg.Range], range => Assert.Equal(
            (display.WhiteLuminance, display.MaxLuminance, display.MinLuminance, display.HlgWhiteLevel),
            (range.WhiteLuminance, range.MaxLuminance, range.MinLuminance, range.HlgWhiteLevel)));
    }

    public static TheoryData<string, ImagingReason> InvalidTransferTokens { get; } = new() {
        { "unknown-curve", ImagingReason.Missing },
        { "gamma:notanumber", ImagingReason.Malformed },
        { "gamma:0", ImagingReason.Range },
        { "gamma:1:0.055", ImagingReason.Range },
        { "gamma:2.2:-0.1", ImagingReason.Range },
        { "gamma:NaN", ImagingReason.Range },
        { "pq:0:1000", ImagingReason.Range },
        { "hlg:100:Infinity", ImagingReason.Range },
        { "gamma:2.4:0.055:1", ImagingReason.Malformed },
        { "pq:100:1000:0:0.5:1", ImagingReason.Malformed },
    };

    [Theory]
    [MemberData(nameof(InvalidTransferTokens), DisableDiscoveryEnumeration = true)]
    public void TransferReaderDistinguishesUnknownMalformedAndUnusableValues(string token, ImagingReason reason) => Expect.FailedReason(Transfer.Read(token), reason);

    [Fact]
    public void SameGamutHdrConversionScalesLinearLightBetweenDifferentWhites() {
        ColorEncoding source = new(Gamut.Rec2020, Transfer.Pq.Of(new DynamicRange(100d, 1000d, 0d)).ThrowIfFail());
        ColorEncoding target = new(Gamut.Rec2020, Transfer.Pq.Of(new DynamicRange(200d, 1000d, 0d)).ThrowIfFail());

        Seq<ColorTransform> steps = source.To(target).Steps;
        ColorTransform.Affine scale = Assert.Single(steps.OfType<ColorTransform.Affine>());

        Assert.Equal(new Vector3(0.125f, 0.5f, 2f), Vector3.Transform(new Vector3(0.25f, 1f, 4f), scale.Matrix));
        Assert.Collection(steps,
            static step => Assert.True(Assert.IsType<ColorTransform.Transfer>(step).Inverted),
            static step => Assert.IsType<ColorTransform.Affine>(step),
            static step => Assert.False(Assert.IsType<ColorTransform.Transfer>(step).Inverted));
    }

    // --- [CICP]

    [Fact]
    public void CicpCarriesPqAnd2020PrimariesWithoutARgbMatrix() {
        ColorEncoding encoding = ColorEncoding.Of(new CicpProfile {
            ColorPrimaries = CicpColorPrimaries.ItuRBt2020_2,
            TransferCharacteristics = CicpTransferCharacteristics.SmpteSt2084,
            MatrixCoefficients = CicpMatrixCoefficients.Identity,
            FullRange = true,
        }).ThrowIfFail();

        Assert.Equal(new ColorEncoding(Gamut.Rec2020, Transfer.Pq.High), encoding);
    }

    [Fact]
    public void CicpRefusesAYcbcrMatrixInAnRgbDecoder()
        => Expect.FailedReason(ColorEncoding.Of(new CicpProfile {
            ColorPrimaries = CicpColorPrimaries.ItuRBt709_6,
            TransferCharacteristics = CicpTransferCharacteristics.Iec61966_2_1,
            MatrixCoefficients = CicpMatrixCoefficients.ItuRBt709_6,
            FullRange = true,
        }), ImagingReason.Unsupported);

    // --- [ICC]

    public static TheoryData<ColorEncoding, int, int, int, int> ProfileColors { get; } = new() {
        { new(Gamut.StandardRgb, Transfer.Gamma.Srgb), 128, 32, 128, 224 },
        { new(Gamut.DisplayP3, new Transfer.Linear()), 188, 57, 190, 246 },
        { new(Gamut.Rec2020, Transfer.Gamma.Rec1886), 121, 0, 126, 231 },
    };

    [Theory]
    [MemberData(nameof(ProfileColors), DisableDiscoveryEnumeration = true)]
    public async Task AnIndependentIccReaderSeesTheIntendedPrimariesAndTone(ColorEncoding encoding, int neutral, int red, int green, int blue) {
        DateTimeOffset stamp = new(2026, 6, 15, 12, 30, 45, TimeSpan.Zero);
        byte[] bytes = encoding.Icc(stamp).IfNone(static () => throw new InvalidOperationException("Expected an ICC profile")).ToByteArray();

        IccReport report = await probe.ReadIccAsync(bytes, TestContext.Current.CancellationToken);

        Assert.Collection(report.ConvertedSamples,
            static black => Assert.Equal([0, 0, 0], black),
            gray => Assert.All(gray, code => Assert.InRange(code, neutral - 2, neutral + 2)),
            static white => Assert.Equal([255, 255, 255], white),
            rgb => {
                Assert.Equal(3, rgb.Length);
                Assert.InRange(rgb[0], int.Max(0, red - 2), red + 2);
                Assert.InRange(rgb[1], green - 2, green + 2);
                Assert.InRange(rgb[2], blue - 2, blue + 2);
            });
    }

    [Theory]
    [InlineData(1d, 0d, 0d, 0.65d, 0.32d)]
    [InlineData(0d, 1d, 0d, 0.28d, 0.62d)]
    [InlineData(0d, 0d, 1d, 0.14d, 0.05d)]
    public void ACustomGamutReadsBackFromItsOwnIccProfileAtItsStatedPrimaries(double red, double green, double blue, double x, double y) {
        Gamut stated = Gamut.Of(new(0.65d, 0.32d), new(0.28d, 0.62d), new(0.14d, 0.05d), XyzConfiguration.D65.WhitePoint).ThrowIfFail();
        IccProfile profile = new ColorEncoding(stated, Transfer.Gamma.Rec1886).Icc().IfNone(static () => throw new InvalidOperationException("Expected an ICC profile"));
        ColorEncoding read = ColorEncoding.Of(profile).IfNone(static () => throw new InvalidOperationException("Expected the profile to decode"));
        Chromaticity primary = new Unicolour(read.Gamut.Configuration, ColourSpace.RgbLinear, red, green, blue).Chromaticity;

        Assert.Equal(Transfer.Gamma.Rec1886, read.Transfer);
        Expect.Close(new Vector2((float)x, (float)y), new Vector2((float)primary.X, (float)primary.Y), 2e-4);
    }

    public static TheoryData<float, float> IccOutOfRange { get; } = new() {
        { float.BitIncrement(1f), 0.055f },
        { 100_000f, 0f },
    };

    [Theory]
    [MemberData(nameof(IccOutOfRange))]
    public void IccRefusesTransferCoefficientsThatOverflowSignedFixedPoint(float exponent, float offset) {
        Transfer.Gamma gamma = Transfer.Gamma.Of(exponent, offset).ThrowIfFail();

        Assert.True(new ColorEncoding(Gamut.StandardRgb, gamma).Icc().IsNone);
    }
}
