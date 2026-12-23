using System.Globalization;
using System.Numerics;
using System.Text;
using System.Xml.Linq;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Testing;
using TinyEXR;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ProcessListTests {

    // --- [NODES]

    [Fact]
    public void BypassedNodesAndPrivateMetadataHaveNoEffectOnPixels() {
        ColorTransform transform = LutFormat.Ctf.Decode("""
            <ProcessList id="bypass" version="2.1">
                <Info><PrivateExtension /></Info>
                <Matrix inBitDepth="32f" outBitDepth="32f" bypass="true">
                    <Array dim="3 3">9 0 0 0 9 0 0 0 9</Array>
                </Matrix>
                <Matrix inBitDepth="32f" outBitDepth="32f">
                    <Array dim="3 4">1 0 0 0.25 0 2 0 0 0 0 1 -0.25</Array>
                </Matrix>
            </ProcessList>
            """u8.ToArray()).ThrowIfFail();

        Matrix4x4 applied = transform.Steps.Fold(Matrix4x4.Identity, static (combined, step) => combined * Assert.IsType<ColorTransform.Affine>(step).Matrix);
        Assert.Equal(new Vector3(0.5f, 1f, 1.25f), Vector3.Transform(new Vector3(0.25f, 0.5f, 1.5f), applied));
    }

    [Theory]
    [InlineData("noClamp", "<minInValue>0</minInValue><minOutValue>0</minOutValue>")]
    [InlineData("Clamp", "<minInValue>0</minInValue><minOutValue>0.25</minOutValue>")]
    [InlineData("Clamp", "<minInValue>0</minInValue>")]
    public void AOneSidedRangeRequiresClampingAndAnUnchangedBound(string style, string limits)
        => Expect.FailedReason(LutFormat.Clf.Decode(Encoding.UTF8.GetBytes($"""
            <ProcessList id="limits" compCLFversion="3.0">
                <Range inBitDepth="32f" outBitDepth="32f" style="{style}">{limits}</Range>
            </ProcessList>
            """)), ImagingReason.Malformed);

    [Theory]
    [InlineData("<Log inBitDepth=\"32f\" outBitDepth=\"32f\" style=\"linToLog\" />")]
    [InlineData("<Exponent inBitDepth=\"32f\" outBitDepth=\"32f\" style=\"basicFwd\" />")]
    public void ParametricNodesRefuseMissingParameterElements(string node)
        => Expect.FailedReason(LutFormat.Clf.Decode(Encoding.UTF8.GetBytes($"""
            <ProcessList id="parameters" compCLFversion="3.0">{node}</ProcessList>
            """)), ImagingReason.Malformed);

    [Fact]
    public void ClfRefusesAFunctionReservedForCtf()
        => Expect.FailedReason(LutFormat.Clf.Decode("""
            <ProcessList id="ctf-in-clf" compCLFversion="3.0">
                <FixedFunction inBitDepth="32f" outBitDepth="32f" style="GamutComp13Fwd" params="1.147 1.264 1.312 0.815 0.803 0.88 1.2" />
            </ProcessList>
            """u8.ToArray()), ImagingReason.Unsupported);

    [Theory]
    [InlineData("GamutComp13Fwd", false)]
    [InlineData("GamutComp13Rev", true)]
    public void CtfCompressionKeepsItsDirectionAndMapsThresholdsSeparatelyFromLimits(string style, bool reversed) {
        ColorTransform transform = LutFormat.Ctf.Decode(Encoding.UTF8.GetBytes($"""
            <ProcessList id="compression" version="2.1">
                <FixedFunction inBitDepth="32f" outBitDepth="32f" style="{style}" params="1.25 1.5 1.75 0.25 0.5 0.75 2" />
            </ProcessList>
            """)).ThrowIfFail();

        ColorTransform.GamutCompression compression = Assert.IsType<ColorTransform.GamutCompression>(transform);
        Assert.Equal(reversed, compression.Inverted);
        Assert.Equal(new Vector3(0.25f, 0.5f, 0.75f), compression.Compression.Threshold);
        Assert.Equal(new Vector3(1.25f, 1.5f, 1.75f), compression.Compression.Limit);
        Assert.Equal(2f, compression.Compression.Power);
    }

    [Fact]
    public async Task AnAscCorrectionStoresTheUnclampedForwardGradeAndReopensItEqual() {
        ColorTransform.Cdl grade = new(CdlStyle.FwdNoClamp, new Vector3(1.25f, 0.5f, 2f), new Vector3(0.125f, -0.25f, 0f), new Vector3(1f, 0.5f, 2f), 0.75f);
        await using MemoryStream stream = new();
        await LutFormat.ColorCorrection.Encode(grade, "grade", FileMetadata.Empty).ThrowIfFail()(stream).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(grade, LutFormat.ColorCorrection.Decode(stream.ToArray()).ThrowIfFail());
    }

    public static TheoryData<CdlStyle> ClampingOrReversedStyles { get; } = [CdlStyle.Fwd, CdlStyle.Rev, CdlStyle.RevNoClamp];

    [Theory]
    [MemberData(nameof(ClampingOrReversedStyles), DisableDiscoveryEnumeration = true)]
    public void AnAscCorrectionRefusesTheStylesItCannotStore(CdlStyle style)
        => _ = Expect.FailedReason(LutFormat.ColorCorrection.Encode(new ColorTransform.Cdl(style, Vector3.One, Vector3.Zero, Vector3.One, 1f), "grade",
            FileMetadata.Empty), ImagingReason.Unsupported);

    // --- [TABLES]

    [Fact]
    public void RawHalfCodesPreserveSignedValuesAndSubnormals() {
        ColorTransform transform = LutFormat.Clf.Decode("""
            <ProcessList id="raw" compCLFversion="3.0">
                <LUT1D inBitDepth="16f" outBitDepth="16f" rawHalfs="true">
                    <Array dim="2 3">49152 1 15360 31743 32769 14336</Array>
                </LUT1D>
            </ProcessList>
            """u8.ToArray()).ThrowIfFail();

        float smallestSubnormal = float.ScaleB(1f, -24);
        Assert.Equal([-2f, smallestSubnormal, 1f, 65504f, -smallestSubnormal, 0.5f],
            Assert.IsType<ColorTransform.ChannelCurve>(transform).Table.Data.ToArray());
    }

    [Theory]
    [InlineData("-1")]
    [InlineData("65536")]
    [InlineData("15360.5")]
    public void RawHalfCodesRefuseValuesThatAreNotUnsignedSixteenBitPatterns(string code)
        => Expect.FailedReason(LutFormat.Clf.Decode(Encoding.UTF8.GetBytes($"""
            <ProcessList id="raw" compCLFversion="3.0">
                <LUT1D inBitDepth="16f" outBitDepth="16f" rawHalfs="true">
                    <Array dim="2 1">0 {code}</Array>
                </LUT1D>
            </ProcessList>
            """)), ImagingReason.Malformed);

    [Fact]
    public void AClfVolumeUsesBlueFastestOnDiskAndRedFastestInTheLattice() {
        ColorTransform transform = LutFormat.Clf.Decode("""
            <ProcessList id="cube" compCLFversion="3.0">
                <LUT3D inBitDepth="32f" outBitDepth="10i" interpolation="tetrahedral">
                    <Array dim="2 2 2 3">
                        0 0 0  0 0 2046  0 1023 0  0 1023 2046
                        -1023 0 0  -1023 0 2046  -1023 1023 0  -1023 1023 2046
                    </Array>
                </LUT3D>
            </ProcessList>
            """u8.ToArray()).ThrowIfFail();

        ColorTransform.Cube cube = Assert.IsType<ColorTransform.Cube>(transform);
        Assert.Equal(LutInterpolation.Tetrahedral, cube.Interpolation);
        Expect.Close([0, 0, 0, -1, 0, 0, 0, 1, 0, -1, 1, 0, 0, 0, 2, -1, 0, 2, 0, 1, 2, -1, 1, 2],
            cube.Lattice.Data, 1e-6f);
    }

    [Fact]
    public async Task AnInverseLutExportsAsAnInverseNodeWithoutResamplingTheForwardTable() {
        float[] samples = [0f, 0f, 0f, 0.125f, 0.25f, 0.5f, 1f, 1f, 1f];
        Lut1D table = Lut1D.From(samples, Vector3.Zero, Vector3.One).ThrowIfFail();
        ColorTransform inverse = new ColorTransform.ChannelCurve(table).Inverse().ThrowIfFail();
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await using MemoryStream stream = new();
        await LutFormat.Ctf.Encode(inverse, nameof(AnInverseLutExportsAsAnInverseNodeWithoutResamplingTheForwardTable), FileMetadata.Empty)
            .ThrowIfFail()(stream).RunAsync(cancellation);

        stream.Position = 0;
        XDocument xml = await XDocument.LoadAsync(stream, LoadOptions.None, cancellation);
        XElement inverseNode = Assert.Single(xml.Descendants("InverseLUT1D"));
        XElement array = Assert.Single(inverseNode.Elements("Array"));
        Assert.Equal(samples,
            array.Value.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)
                .Select(static value => float.Parse(value, CultureInfo.InvariantCulture)));
    }

    [Fact]
    public void AnIndexMapPlacesItsInputsOnTheTableEnds() {
        ColorTransform transform = LutFormat.Clf.Decode("""
            <ProcessList id="indexed" compCLFversion="3.0">
                <LUT1D inBitDepth="32f" outBitDepth="32f">
                    <IndexMap dim="2">0.25@0 0.75@1</IndexMap>
                    <Array dim="2 1">0 1</Array>
                </LUT1D>
            </ProcessList>
            """u8.ToArray()).ThrowIfFail();

        Assert.Collection(transform.Steps,
            static step => Assert.Equal(new ColorTransform.Range(Some((0.25f, 0f)), Some((0.75f, 1f))), step),
            static step => Expect.Close([0f, 0f, 0f, 1f, 1f, 1f], Assert.IsType<ColorTransform.ChannelCurve>(step).Table.Data, 0f));
    }

    [Theory]
    [InlineData("0.5@0 0.5@1")]
    [InlineData("0.75@0 0.25@1")]
    [InlineData("0.25@1 0.75@0")]
    public void AnIndexMapWhoseEndsMeetOrDescendIsRefused(string map)
        => _ = Expect.FailedReason(LutFormat.Clf.Decode(Encoding.UTF8.GetBytes($"""
            <ProcessList id="indexed" compCLFversion="3.0">
                <LUT1D inBitDepth="32f" outBitDepth="32f">
                    <IndexMap dim="2">{map}</IndexMap>
                    <Array dim="2 1">0 1</Array>
                </LUT1D>
            </ProcessList>
            """)), ImagingReason.Malformed);

    [Fact]
    public void AHalfDomainCurveWithAnUndefinedEntryIsNotWrittenAsTextItCannotReopen()
        => _ = Expect.FailedReason(LutFormat.Clf.Encode(
            new ColorTransform.ChannelCurve(
                Lut1D.From((float[])[float.NaN, .. new float[3 * (ushort.MaxValue + 1) - 1]], Vector3.Zero, Vector3.One, halfDomain: true).ThrowIfFail(), HueAdjust: false),
            "half", FileMetadata.Empty), ImagingReason.Unsupported);

    [Fact]
    public async Task AFiniteHalfDomainCurveIsWrittenUnnormalizedAndReopensEqual() {
        float[] samples = [.. Enumerable.Range(0, 3 * (ushort.MaxValue + 1)).Select(static at => at / 3 / (float)ushort.MaxValue)];
        Lut1D table = Lut1D.From(samples, Vector3.Zero, Vector3.One, halfDomain: true).ThrowIfFail();
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await using MemoryStream stream = new();
        await LutFormat.Clf.Encode(new ColorTransform.ChannelCurve(table), "half", FileMetadata.Empty).ThrowIfFail()(stream).RunAsync(cancellation);

        stream.Position = 0;
        XDocument xml = await XDocument.LoadAsync(stream, LoadOptions.None, cancellation);
        Assert.Empty(xml.Descendants("Matrix"));
        Assert.Equal("true", Assert.Single(xml.Descendants("LUT1D")).Attribute("halfDomain")?.Value);
        Lut1D reopened = Assert.IsType<ColorTransform.ChannelCurve>(LutFormat.Clf.Decode(stream.ToArray()).ThrowIfFail()).Table;
        Assert.True(reopened.HalfDomain);
        Assert.Equal(samples, reopened.Data.ToArray());
    }
}
