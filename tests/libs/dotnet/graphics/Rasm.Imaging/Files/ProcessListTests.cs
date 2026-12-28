using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Text;
using System.Xml.Linq;
using CsCheck;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Testing;
using TinyEXR;
using Xunit;

namespace Rasm.Imaging.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ProcessListTests {
    private static byte[] Clf(string nodes, string attributes = "id=\"look\" compCLFversion=\"3.0\"") => Encoding.UTF8.GetBytes($"<ProcessList {attributes}>{nodes}</ProcessList>");

    private static async Task<XDocument> WrittenAsync(LutFormat format, ColorTransform transform) {
        await using MemoryStream stream = new();
        await format.Encode(transform, "look", FileMetadata.Empty).ThrowIfFail()(stream).RunAsync(TestContext.Current.CancellationToken);
        stream.Position = 0;
        return await XDocument.LoadAsync(stream, LoadOptions.None, TestContext.Current.CancellationToken);
    }

    private static IEnumerable<float> Values(XElement array)
        => array.Value.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Select(static value => float.Parse(value, CultureInfo.InvariantCulture));

    // --- [NODES]

    [Theory]
    [InlineData("32f", "32f", 1f, 1f)]
    [InlineData("10i", "12i", 1023f, 4095f)]
    public void MatricesPreserveOrderAndPrecisionAcrossBitDepths(string inputDepth, string outputDepth, float inputScale, float outputScale) {
        ColorTransform transform = LutFormat.Clf.Decode(Clf(string.Create(CultureInfo.InvariantCulture, $"""
            <Matrix inBitDepth="{inputDepth}" outBitDepth="32f">
                <Array dim="3 4">
                    {2f / inputScale} {1f / inputScale} 0 1
                    0 {1f / inputScale} {-2f / inputScale} 0.25
                    {1f / inputScale} 0 {3f / inputScale} -0.5
                </Array>
            </Matrix>
            <Matrix inBitDepth="32f" outBitDepth="{outputDepth}">
                <Array dim="3 3">
                    0 {2f * outputScale} 0
                    0 0 {0.5f * outputScale}
                    {4f * outputScale} 0 0
                </Array>
            </Matrix>
            """))).ThrowIfFail();
        Matrix4x4 applied = transform.Steps.Fold(Matrix4x4.Identity, static (combined, step) => combined * Assert.IsType<ColorTransform.Affine>(step).Matrix);

        Gen.Int[-64, 64].Select(Gen.Int[-64, 64], Gen.Int[-64, 64]).Sample(components => {
            Vector3 input = new Vector3(components.Item1, components.Item2, components.Item3) / 16f;
            Vector3 expected = new(2f * input.Y - 4f * input.Z + 0.5f, 0.5f * input.X + 1.5f * input.Z - 0.25f, 8f * input.X + 4f * input.Y + 4f);
            Expect.Close(expected, Vector3.Transform(input, applied), 2e-5f);
        });
    }

    [Fact]
    public async Task AffineExportWritesRowMajorCoefficientsWithOffsetsInTheFourthColumn() {
        XElement array = Assert.Single((await WrittenAsync(LutFormat.Clf, new ColorTransform.Affine(new Matrix4x4(
            0f, 0f, 4f, 0f,
            2f, 0f, 0f, 0f,
            0f, 0.5f, 0f, 0f,
            1f, -0.5f, 0.25f, 1f)))).Descendants("Array"));

        Assert.Equal("3 4", array.Attribute("dim")?.Value);
        Assert.Equal([0f, 2f, 0f, 1f, 0f, 0f, 0.5f, -0.5f, 4f, 0f, 0f, 0.25f], Values(array));
    }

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

        Assert.Equal(new Vector3(0.5f, 1f, 1.25f), Vector3.Transform(new Vector3(0.25f, 0.5f, 1.5f), Assert.IsType<ColorTransform.Affine>(Assert.Single(transform.Steps)).Matrix));
    }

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
        Assert.Equal((reversed, new Vector3(0.25f, 0.5f, 0.75f), new Vector3(1.25f, 1.5f, 1.75f), 2f),
            (compression.Inverted, compression.Compression.Threshold, compression.Compression.Limit, compression.Compression.Power));
    }

    [Fact]
    public async Task AnAscCorrectionInsideADecisionListReadsAndIsWrittenBackEqual() {
        ColorTransform.Cdl grade = new(new Vector3(1.25f, 0.5f, 2f), new Vector3(0.125f, -0.25f, 0f), new Vector3(1f, 0.5f, 2f), 0.75f);

        Assert.Equal(grade, LutFormat.ColorDecisionList.Decode("""
            <ColorDecisionList xmlns="urn:ASC:CDL:v1.01">
                <ColorDecision>
                    <ColorCorrection id="look">
                        <SOPNode><Slope>1.25 0.5 2</Slope><Offset>0.125 -0.25 0</Offset><Power>1 0.5 2</Power></SOPNode>
                        <SatNode><Saturation>0.75</Saturation></SatNode>
                    </ColorCorrection>
                </ColorDecision>
            </ColorDecisionList>
            """u8.ToArray()).ThrowIfFail());
        await Assert.AllAsync(new[] { LutFormat.ColorDecisionList, LutFormat.ColorCorrection }, async format =>
            Assert.Equal(grade, format.Decode(Encoding.UTF8.GetBytes((await WrittenAsync(format, grade)).ToString())).ThrowIfFail()));
    }

    // --- [TABLES]

    [Fact]
    public void RawHalfCodesPreserveSignedValuesAndSubnormals() {
        ColorTransform transform = LutFormat.Clf.Decode(Clf("""
            <LUT1D inBitDepth="16f" outBitDepth="16f" rawHalfs="true"><Array dim="2 3">49152 1 15360 31743 32769 14336</Array></LUT1D>
            """)).ThrowIfFail();

        float smallestSubnormal = float.ScaleB(1f, -24);
        Assert.Equal([-2f, smallestSubnormal, 1f, 65504f, -smallestSubnormal, 0.5f],
            Assert.IsType<ColorTransform.ChannelCurve>(transform).Table.Data.ToArray());
    }

    [Fact]
    public void AClfVolumeUsesBlueFastestOnDiskAndRedFastestInTheLattice() {
        ColorTransform transform = LutFormat.Clf.Decode(Clf("""
            <LUT3D inBitDepth="32f" outBitDepth="10i" interpolation="tetrahedral">
                <Array dim="2 2 2 3">
                    0 0 0  0 0 2046  0 1023 0  0 1023 2046
                    -1023 0 0  -1023 0 2046  -1023 1023 0  -1023 1023 2046
                </Array>
            </LUT3D>
            """)).ThrowIfFail();

        ColorTransform.Cube cube = Assert.IsType<ColorTransform.Cube>(transform);
        Assert.Equal(LutInterpolation.Tetrahedral, cube.Interpolation);
        Expect.Close([0, 0, 0, -1, 0, 0, 0, 1, 0, -1, 1, 0, 0, 0, 2, -1, 0, 2, 0, 1, 2, -1, 1, 2],
            cube.Lattice.Data, 1e-6f);
    }

    [Fact]
    public async Task AnInverseLutExportsAsAnInverseNodeWithoutResamplingTheForwardTable() {
        float[] samples = [0f, 0f, 0f, 0.125f, 0.25f, 0.5f, 1f, 1f, 1f];
        ColorTransform inverse = new ColorTransform.ChannelCurve(Lut1D.From(samples, Vector3.Zero, Vector3.One).ThrowIfFail()).Inverse().ThrowIfFail();

        XElement node = Assert.Single((await WrittenAsync(LutFormat.Ctf, inverse)).Descendants("InverseLUT1D"));
        Assert.Equal(samples, Values(Assert.Single(node.Elements("Array"))));
    }

    [Fact]
    public void AnIndexMapPlacesItsInputsOnTheTableEnds() {
        ColorTransform transform = LutFormat.Clf.Decode(Clf("""
            <LUT1D inBitDepth="32f" outBitDepth="32f"><IndexMap dim="2">0.25@0 0.75@1</IndexMap><Array dim="2 1">0 1</Array></LUT1D>
            """)).ThrowIfFail();

        Assert.Collection(transform.Steps,
            static step => Assert.Equal(new ColorTransform.Range(Some((0.25f, 0f)), Some((0.75f, 1f))), step),
            static step => Expect.Close([0f, 0f, 0f, 1f, 1f, 1f], Assert.IsType<ColorTransform.ChannelCurve>(step).Table.Data, 0f));
    }

    [Fact]
    public async Task AFiniteHalfDomainCurveIsWrittenUnnormalizedAndReopensEqual() {
        float[] samples = [.. Enumerable.Range(0, 3 * (ushort.MaxValue + 1)).Select(static at => at / 3 / (float)ushort.MaxValue)];

        XDocument written = await WrittenAsync(LutFormat.Clf, new ColorTransform.ChannelCurve(Lut1D.From(samples, Vector3.Zero, Vector3.One, halfDomain: true).ThrowIfFail()));

        Assert.Equal("true", Assert.Single(Assert.IsType<XElement>(written.Root).Elements()).Attribute("halfDomain")?.Value);
        Lut1D reopened = Assert.IsType<ColorTransform.ChannelCurve>(LutFormat.Clf.Decode(Encoding.UTF8.GetBytes(written.ToString())).ThrowIfFail()).Table;
        Assert.True(reopened.HalfDomain);
        Assert.Equal(samples, reopened.Data.ToArray());
    }

    // --- [REFUSALS]

    public static TheoryData<string> Malformed => [
        """<Matrix inBitDepth="14i" outBitDepth="32f"><Array dim="3 3">1 0 0 0 1 0 0 0 1</Array></Matrix>""",
        """<Matrix inBitDepth="32f" outBitDepth="32F"><Array dim="3 3">1 0 0 0 1 0 0 0 1</Array></Matrix>""",
        """
        <Matrix inBitDepth="32f" outBitDepth="10i"><Array dim="3 3">1023 0 0 0 1023 0 0 0 1023</Array></Matrix>
        <Matrix inBitDepth="12i" outBitDepth="32f"><Array dim="3 3">0.25 0 0 0 0.5 0 0 0 1</Array></Matrix>
        """,
        """<Range inBitDepth="32f" outBitDepth="32f" style="noClamp"><minInValue>0</minInValue><minOutValue>0</minOutValue></Range>""",
        """<Range inBitDepth="32f" outBitDepth="32f" style="Clamp"><minInValue>0</minInValue><minOutValue>0.25</minOutValue></Range>""",
        """<Range inBitDepth="32f" outBitDepth="32f" style="Clamp"><minInValue>0</minInValue></Range>""",
        """<Log inBitDepth="32f" outBitDepth="32f" style="linToLog" />""",
        """<Exponent inBitDepth="32f" outBitDepth="32f" style="basicFwd" />""",
        """<LUT1D inBitDepth="16f" outBitDepth="16f" rawHalfs="true"><Array dim="2 1">0 65536</Array></LUT1D>""",
        """<LUT1D inBitDepth="16f" outBitDepth="16f" rawHalfs="true"><Array dim="2 1">0 -1</Array></LUT1D>""",
        """<LUT1D inBitDepth="16f" outBitDepth="16f" rawHalfs="true"><Array dim="2 1">0 15360.5</Array></LUT1D>""",
        """<LUT1D inBitDepth="32f" outBitDepth="32f"><IndexMap dim="2">0.5@0 0.5@1</IndexMap><Array dim="2 1">0 1</Array></LUT1D>""",
        """<LUT1D inBitDepth="32f" outBitDepth="32f"><IndexMap dim="2">0.75@0 0.25@1</IndexMap><Array dim="2 1">0 1</Array></LUT1D>""",
        """<LUT1D inBitDepth="32f" outBitDepth="32f"><IndexMap dim="2">0.25@1 0.75@0</IndexMap><Array dim="2 1">0 1</Array></LUT1D>""",
    ];

    [Theory]
    [MemberData(nameof(Malformed))]
    public void ANodeTheStandardRulesOutIsRefused(string nodes) => Expect.FailedReason(LutFormat.Clf.Decode(Clf(nodes)), ImagingReason.Malformed);

    [Theory]
    [InlineData("id=\"look\"")]
    [InlineData("compCLFversion=\"3.0\"")]
    public void AListWithoutItsIdentityOrVersionIsRefused(string attributes)
        => Expect.FailedReason(LutFormat.Clf.Decode(Clf("""<Matrix inBitDepth="32f" outBitDepth="32f"><Array dim="3 3">1 0 0 0 1 0 0 0 1</Array></Matrix>""", attributes)), ImagingReason.Malformed);

    [Fact]
    public void ClfRefusesAFunctionReservedForCtf()
        => Expect.FailedReason(LutFormat.Clf.Decode(Clf("""<FixedFunction inBitDepth="32f" outBitDepth="32f" style="GamutComp13Fwd" params="1.147 1.264 1.312 0.815 0.803 0.88 1.2" />""")),
            ImagingReason.Unsupported);
}
