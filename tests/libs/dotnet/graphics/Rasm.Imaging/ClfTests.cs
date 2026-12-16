using System.Globalization;
using System.Numerics;
using System.Text;
using System.Xml.Linq;
using CsCheck;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests;

public sealed class ClfTests {
    [Theory]
    [InlineData("32f", "32f", 1f, 1f)]
    [InlineData("10i", "12i", 1023f, 4095f)]
    public void MatricesPreserveOrderAndPrecisionAcrossBitDepths(string inputDepth, string outputDepth, float inputScale, float outputScale) {
        byte[] xml = Encoding.UTF8.GetBytes(string.Create(CultureInfo.InvariantCulture, $"""
            <ProcessList id="ordered-matrices" compCLFversion="3.0">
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
            </ProcessList>
            """));
        ColorTransform transform = LutFormat.Clf.Decode(xml).ThrowIfFail();
        Matrix4x4 applied = transform.Steps.Fold(Matrix4x4.Identity, static (combined, step) => combined * Assert.IsType<ColorTransform.Affine>(step).Matrix);

        Gen.Int[-64, 64].Select(Gen.Int[-64, 64], Gen.Int[-64, 64]).Sample(components => {
            Vector3 input = new Vector3(components.Item1, components.Item2, components.Item3) / 16f;
            Vector3 expected = new(2f * input.Y - 4f * input.Z + 0.5f, 0.5f * input.X + 1.5f * input.Z - 0.25f, 8f * input.X + 4f * input.Y + 4f);
            Expect.Close(expected, Vector3.Transform(input, applied), 2e-5f, static (left, right) => Vector3.Distance(left, right));
        });
    }

    [Theory]
    [InlineData("14i", "32f")]
    [InlineData("32f", "32F")]
    public void MatrixRejectsDepthsOutsideTheFormat(string input, string output)
        => Expect.FailedReason(LutFormat.Clf.Decode(Encoding.UTF8.GetBytes($"""
            <ProcessList id="bit-depth" compCLFversion="3.0">
                <Matrix inBitDepth="{input}" outBitDepth="{output}">
                    <Array dim="3 3">1 0 0 0 1 0 0 0 1</Array>
                </Matrix>
            </ProcessList>
            """)), ImagingReason.Malformed);

    [Fact]
    public async Task AffineExportWritesRowMajorCoefficientsWithOffsetsInTheFourthColumn() {
        ColorTransform transform = new ColorTransform.Affine(new Matrix4x4(
            0f, 0f, 4f, 0f,
            2f, 0f, 0f, 0f,
            0f, 0.5f, 0f, 0f,
            1f, -0.5f, 0.25f, 1f));
        FileMetadata metadata = new("Studio", DateTimeOffset.UnixEpoch, 72, Empty);
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await using MemoryStream stream = new();
        await LutFormat.Clf.Encode(transform, nameof(AffineExportWritesRowMajorCoefficientsWithOffsetsInTheFourthColumn), metadata)
            .ThrowIfFail()(stream).RunAsync(cancellation);

        stream.Position = 0;
        XDocument xml = await XDocument.LoadAsync(stream, LoadOptions.None, cancellation);
        XElement array = Assert.Single(xml.Descendants("Array"));

        Assert.Equal([3, 4], Assert.IsType<XAttribute>(array.Attribute("dim")).Value.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)
            .Select(static value => int.Parse(value, CultureInfo.InvariantCulture)));
        Assert.Equal([0f, 2f, 0f, 1f, 0f, 0f, 0.5f, -0.5f, 4f, 0f, 0f, 0.25f],
            array.Value.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)
                .Select(static value => float.Parse(value, CultureInfo.InvariantCulture)));
    }

    [Theory]
    [InlineData("")]
    [InlineData("id=\"missing-version\"")]
    [InlineData("compCLFversion=\"3.0\"")]
    public void ReaderRefusesMissingRequiredProcessListAttributes(string attributes)
        => Expect.FailedReason(LutFormat.Clf.Decode(Encoding.UTF8.GetBytes($"""
            <ProcessList {attributes}>
                <Matrix inBitDepth="32f" outBitDepth="32f">
                    <Array dim="3 3">1 0 0 0 1 0 0 0 1</Array>
                </Matrix>
            </ProcessList>
            """)), ImagingReason.Malformed);

    [Fact]
    public void SuccessiveNodesMustAgreeOnTheirIntermediateBitDepth()
        => Expect.FailedReason(LutFormat.Clf.Decode("""
            <ProcessList id="discontinuous-depth" compCLFversion="3.0">
                <Matrix inBitDepth="32f" outBitDepth="10i">
                    <Array dim="3 3">1023 0 0 0 1023 0 0 0 1023</Array>
                </Matrix>
                <Matrix inBitDepth="12i" outBitDepth="32f">
                    <Array dim="3 3">0.25 0 0 0 0.5 0 0 0 1</Array>
                </Matrix>
            </ProcessList>
            """u8.ToArray()), ImagingReason.Malformed);

    [Fact]
    public void ExportRefusesAChainThatWouldLoseOneOfItsTransforms() {
        ColorTransform transform = ColorTransform.Of([
            new ColorTransform.Affine(Matrix4x4.CreateScale(2f)),
            new ColorTransform.PbrNeutral(),
        ]);
        FileMetadata metadata = new("Studio", DateTimeOffset.UnixEpoch, 72, Empty);

        _ = Expect.FailedReason(LutFormat.Clf.Encode(transform, nameof(ExportRefusesAChainThatWouldLoseOneOfItsTransforms), metadata), ImagingReason.Unsupported);
    }
}
