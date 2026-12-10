using System.Numerics;
using System.Text;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Testing;
using TinyEXR;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ProcessListTests {
    private static readonly FileMetadata s_metadata = new("Rasm.Imaging.Tests", DateTimeOffset.UnixEpoch, 72, Empty);

    // --- [CLF_NODES]

    [Fact]
    public async Task ClfDecodesAndRoundTripsAllSupportedNodesMetadataAndBypass() {
        byte[] xml = Encoding.UTF8.GetBytes("""
            <?xml version="1.0" encoding="UTF-8"?>
            <ProcessList id="all-clf" compCLFversion="3">
                <Description>Smoke</Description>
                <InputDescriptor>scene</InputDescriptor>
                <OutputDescriptor>display</OutputDescriptor>
                <Info><AppRelease>1.0</AppRelease></Info>
                <Matrix inBitDepth="32f" outBitDepth="32f" bypass="true">
                    <Array dim="3 3">9 0 0 0 9 0 0 0 9</Array>
                </Matrix>
                <LUT1D inBitDepth="32f" outBitDepth="32f" hueAdjust="dw3">
                    <IndexMap>0@0 2@1</IndexMap>
                    <Array dim="2 1">0.0 1.0</Array>
                </LUT1D>
                <LUT3D inBitDepth="32f" outBitDepth="32f" interpolation="tetrahedral">
                    <Array dim="2 2 2 3">
                        0 0 0  0 0 1  0 1 0  0 1 1
                        1 0 0  1 0 1  1 1 0  1 1 1
                    </Array>
                </LUT3D>
                <Range inBitDepth="32f" outBitDepth="32f" style="Clamp">
                    <minInValue>0</minInValue>
                    <minOutValue>0</minOutValue>
                </Range>
                <Log inBitDepth="32f" outBitDepth="32f" style="log10" />
                <Log inBitDepth="32f" outBitDepth="32f" style="cameraLinToLog">
                    <LogParams base="2" logSideSlope="0.1" logSideOffset="0.5" linSideSlope="1" linSideOffset="0.01" linSideBreak="0.02" />
                </Log>
                <Log inBitDepth="32f" outBitDepth="32f" style="linToLog">
                    <LogParams gamma="0.6" refWhite="685" refBlack="95" highlight="1.0" shadow="0.0" />
                </Log>
                <Exponent inBitDepth="32f" outBitDepth="32f" style="monCurveFwd">
                    <ExponentParams channel="R" exponent="2.2" offset="0.05" />
                    <ExponentParams channel="G" exponent="2.4" offset="0.055" />
                    <ExponentParams channel="B" exponent="2.6" offset="0.06" />
                </Exponent>
                <ASC_CDL inBitDepth="32f" outBitDepth="32f" style="v1.2_Fwd">
                    <SOPNode><Slope>1.1 1.0 0.9</Slope><Offset>0.01 0 -0.01</Offset><Power>1.0 1.1 0.95</Power></SOPNode>
                    <SatNode><Saturation>1.05</Saturation></SatNode>
                </ASC_CDL>
            </ProcessList>
            """);

        ColorTransform parsed = LutFormat.Clf.Decode(xml).ThrowIfFail();
        Assert.Equal(9, parsed.Steps.Count);
        Assert.IsType<ColorTransform.Range>(parsed.Steps[0]);
        ColorTransform.ChannelCurve curve = Assert.IsType<ColorTransform.ChannelCurve>(parsed.Steps[1]);
        Assert.True(curve.HueAdjust);
        Assert.Equal(LutInterpolation.Tetrahedral, Assert.IsType<ColorTransform.Cube>(parsed.Steps[2]).Interpolation);
        Assert.Equal(10f, Assert.IsType<ColorTransform.Log>(parsed.Steps[4]).Curve.Base);
        Assert.True(Assert.IsType<ColorTransform.Log>(parsed.Steps[5]).Curve.Camera.IsSome);
        Assert.Equal(10f, Assert.IsType<ColorTransform.Log>(parsed.Steps[6]).Curve.Base);
        ColorTransform.Exponent exp = Assert.IsType<ColorTransform.Exponent>(parsed.Steps[7]);
        Assert.Equal(new Vector3(2.2f, 2.4f, 2.6f), exp.Power);
        Assert.Equal(CdlStyle.Fwd, Assert.IsType<ColorTransform.Cdl>(parsed.Steps[8]).Style);

        await using MemoryStream stream = new();
        await LutFormat.Clf.Encode(parsed, "roundtrip", s_metadata).ThrowIfFail()(stream).RunAsync(TestContext.Current.CancellationToken);
        ColorTransform reparsed = LutFormat.Clf.Decode(stream.ToArray()).ThrowIfFail();
        Assert.Equal(parsed.Steps.Count, reparsed.Steps.Count);
    }

    [Fact]
    public void ClfDecodesRawHalfsAndRejectsInvalidBoundsAndCtfOnlyNodes() {
        ushort zero = BitConverter.HalfToUInt16Bits((Half)0f);
        ushort half = BitConverter.HalfToUInt16Bits((Half)0.5f);
        ushort one = BitConverter.HalfToUInt16Bits((Half)1f);
        byte[] rawHalfXml = Encoding.UTF8.GetBytes($"""
            <ProcessList id="raw" compCLFversion="3">
                <LUT1D inBitDepth="16f" outBitDepth="16f" rawHalfs="true">
                    <Array dim="3 1">{zero} {half} {one}</Array>
                </LUT1D>
            </ProcessList>
            """);
        ColorTransform.ChannelCurve rawCurve = Assert.IsType<ColorTransform.ChannelCurve>(LutFormat.Clf.Decode(rawHalfXml).ThrowIfFail());
        Assert.Equal([0f, 0f, 0f, 0.5f, 0.5f, 0.5f, 1f, 1f, 1f], rawCurve.Table.Data.ToArray());

        _ = Expect.FailedReason(LutFormat.Clf.Decode("""
            <ProcessList id="ctf-in-clf" compCLFversion="3">
                <FixedFunction inBitDepth="32f" outBitDepth="32f" style="GamutComp13Fwd" params="1.147 1.264 1.312 0.815 0.803 0.88 1.2" />
            </ProcessList>
            """u8.ToArray()), ImagingReason.Unsupported);

        _ = Expect.FailedReason(LutFormat.Clf.Decode("""
            <ProcessList id="bad-range" compCLFversion="3">
                <Range inBitDepth="32f" outBitDepth="32f" style="noClamp">
                    <minInValue>0</minInValue>
                    <minOutValue>0</minOutValue>
                </Range>
            </ProcessList>
            """u8.ToArray()), ImagingReason.Malformed);

        _ = Expect.FailedReason(LutFormat.Clf.Decode("<NotProcessList />"u8.ToArray()), ImagingReason.Malformed);
        _ = Expect.FailedReason(LutFormat.Clf.Decode("<ProcessList"u8.ToArray()), ImagingReason.Malformed);
    }

    // --- [CTF_EXTENSIONS]

    [Fact]
    public async Task CtfSupportsInverseLut1DGammaAndGamutCompressionFixedFunction() {
        byte[] xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <ProcessList id="ctf-ext" version="2.1">
                <InverseLUT1D inBitDepth="32f" outBitDepth="32f">
                    <Array dim="3 1">0.0 0.25 1.0</Array>
                </InverseLUT1D>
                <Gamma inBitDepth="32f" outBitDepth="32f" style="basicFwd">
                    <GammaParams gamma="2.2" />
                </Gamma>
                <FixedFunction inBitDepth="32f" outBitDepth="32f" style="GamutComp13Fwd" params="1.147 1.264 1.312 0.815 0.803 0.880 1.2" />
                <FixedFunction inBitDepth="32f" outBitDepth="32f" style="GamutComp13Rev" params="1.147 1.264 1.312 0.815 0.803 0.880 1.2" />
            </ProcessList>
            """u8.ToArray();

        ColorTransform parsed = LutFormat.Ctf.Decode(xml).ThrowIfFail();
        Assert.Equal(4, parsed.Steps.Count);
        Assert.True(Assert.IsType<ColorTransform.ChannelCurve>(parsed.Steps[0]).Inversion.IsSome);
        Assert.Equal(new Vector3(2.2f), Assert.IsType<ColorTransform.Exponent>(parsed.Steps[1]).Power);
        Assert.False(Assert.IsType<ColorTransform.GamutCompression>(parsed.Steps[2]).Inverted);
        Assert.True(Assert.IsType<ColorTransform.GamutCompression>(parsed.Steps[3]).Inverted);

        await using MemoryStream stream = new();
        await LutFormat.Ctf.Encode(parsed, "ctf-rt", s_metadata).ThrowIfFail()(stream).RunAsync(TestContext.Current.CancellationToken);
        ColorTransform reparsed = LutFormat.Ctf.Decode(stream.ToArray()).ThrowIfFail();
        Assert.Equal(4, reparsed.Steps.Count);

        _ = Expect.FailedReason(LutFormat.Clf.Encode(parsed.Steps[0], "inv-in-clf", s_metadata), ImagingReason.Unsupported);
    }
}
