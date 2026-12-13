using System.Globalization;
using System.Numerics;
using System.Xml.Linq;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ClfTests {
    private static readonly FileMetadata s_metadata = new("Rasm.Imaging.Tests", DateTimeOffset.UnixEpoch, 72, Empty);

    // --- [READING]

    [Theory]
    [InlineData("32f", "32f", 1f, 1f)]
    [InlineData("16f", "32f", 1f, 1f)]
    [InlineData("10i", "12i", 1023f, 4095f)]
    [InlineData("8i", "16i", 255f, 65535f)]
    public void ClfDecodesNoncommutingMatricesInDocumentOrderAcrossBitDepths(string inDepth, string outDepth, float inScale, float outScale) {
        byte[] text = System.Text.Encoding.UTF8.GetBytes(string.Create(CultureInfo.InvariantCulture, $"""
            <?xml version="1.0" encoding="UTF-8"?>
            <ProcessList id="ordered-matrices" compCLFversion="3">
                <Matrix inBitDepth="{inDepth}" outBitDepth="32f">
                    <Array dim="3 4">
                        {2f / inScale} {1f / inScale} 0 1
                        0 {1f / inScale} {-2f / inScale} 0.25
                        {1f / inScale} 0 {3f / inScale} -0.5
                    </Array>
                </Matrix>
                <Matrix inBitDepth="32f" outBitDepth="{outDepth}">
                    <Array dim="3 3">
                        0 {2f * outScale} 0
                        0 0 {0.5f * outScale}
                        {4f * outScale} 0 0
                    </Array>
                </Matrix>
            </ProcessList>
            """));

        ColorTransform transform = LutFormat.Clf.Decode(text).ThrowIfFail();

        (Vector3 Input, Vector3 Expected)[] vectors = [
            (new(0.25f, 0.5f, 0.75f), new(-1.5f, 1f, 8f)),
            (new(1f, 0f, 0f), new(0.5f, 0.25f, 12f)),
            (new(0f, 1f, 0.5f), new(0.5f, 0.5f, 8f)),
        ];
        Assert.All(vectors, vector => {
            Vector3 actual = transform.Steps.Fold(vector.Input, static (color, step) => Vector3.Transform(color, Assert.IsType<ColorTransform.Affine>(step).Matrix));
            Assert.Equal(vector.Expected.X, actual.X, 1e-4f);
            Assert.Equal(vector.Expected.Y, actual.Y, 1e-4f);
            Assert.Equal(vector.Expected.Z, actual.Z, 1e-4f);
        });
    }

    [Theory]
    [InlineData("14i", "32f")]
    [InlineData("32f", "32F")]
    public void ClfRejectsUnsupportedAndMiscasedBitDepths(string input, string output)
        => Expect.FailedReason(LutFormat.Clf.Decode(System.Text.Encoding.UTF8.GetBytes($"""
            <ProcessList id="bit-depth" compCLFversion="3">
                <Matrix inBitDepth="{input}" outBitDepth="{output}">
                    <Array dim="3 3">1 0 0 0 1 0 0 0 1</Array>
                </Matrix>
            </ProcessList>
            """)), ImagingReason.Malformed);

    // --- [WRITING]

    [Fact]
    public async Task ClfEncodesMatrixAndRangeWithBoundsAndRoundTripsThroughDecode() {
        ColorTransform transform = ColorTransform.Of([
            new ColorTransform.Affine(new Matrix4x4(
                0f, 0f, 4f, 0f,
                2f, 0f, 0f, 0f,
                0f, 0.5f, 0f, 0f,
                1f, -0.5f, 0.25f, 1f)),
            new ColorTransform.Range((0f, 0.125f), (1f, 0.75f), Clamps: false),
        ]);
        await using MemoryStream stream = new();
        Func<Stream, IO<Unit>> write = LutFormat.Clf.Encode(transform, "matrix-then-range", s_metadata).ThrowIfFail();
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await write(stream).RunAsync(cancellation);
        byte[] bytes = stream.ToArray();
        stream.Position = 0;
        XDocument xml = await XDocument.LoadAsync(stream, LoadOptions.None, cancellation);

        XElement root = Assert.IsType<XElement>(xml.Root);
        Assert.Equal("ProcessList", root.Name.LocalName);
        Assert.Equal("3", (string?)root.Attribute("compCLFversion"));
        Assert.Collection(root.Elements(),
            static matrix => {
                Assert.Equal("Matrix", matrix.Name.LocalName);
                Assert.Equal("32f", (string?)matrix.Attribute("inBitDepth"));
                Assert.Equal("32f", (string?)matrix.Attribute("outBitDepth"));
                XElement array = Assert.IsType<XElement>(matrix.Element("Array"));
                Assert.Equal([3, 4], Assert.IsType<XAttribute>(array.Attribute("dim")).Value.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)
                    .Select(static value => int.Parse(value, CultureInfo.InvariantCulture)));
                Assert.Equal([0f, 2f, 0f, 1f, 0f, 0f, 0.5f, -0.5f, 4f, 0f, 0f, 0.25f],
                    array.Value.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)
                        .Select(static value => float.Parse(value, CultureInfo.InvariantCulture)));
            },
            static range => {
                Assert.Equal("Range", range.Name.LocalName);
                Assert.Equal("noClamp", (string?)range.Attribute("style"));
                Assert.Equal(0f, (float?)range.Element("minInValue"));
                Assert.Equal(0.125f, (float?)range.Element("minOutValue"));
                Assert.Equal(1f, (float?)range.Element("maxInValue"));
                Assert.Equal(0.75f, (float?)range.Element("maxOutValue"));
            });

        ColorTransform decoded = LutFormat.Clf.Decode(bytes).ThrowIfFail();
        Assert.Equal(2, decoded.Steps.Count);
        Assert.Equal(Assert.IsType<ColorTransform.Affine>(transform.Steps[0]).Matrix, Assert.IsType<ColorTransform.Affine>(decoded.Steps[0]).Matrix);
        Assert.Equal(transform.Steps[1], decoded.Steps[1]);
    }

    [Fact]
    public async Task EmptyTransformEncodesIdentityMatrixAndUnsupportedStepRefuses() {
        await using MemoryStream stream = new();
        await LutFormat.Clf.Encode(ColorTransform.Of([]), "empty", s_metadata).ThrowIfFail()(stream).RunAsync(TestContext.Current.CancellationToken);
        ColorTransform decoded = LutFormat.Clf.Decode(stream.ToArray()).ThrowIfFail();
        Assert.Equal(Matrix4x4.Identity, Assert.IsType<ColorTransform.Affine>(decoded).Matrix);

        _ = Expect.FailedReason(LutFormat.Clf.Encode(new ColorTransform.PbrNeutral(), "bad", s_metadata), ImagingReason.Unsupported);
    }
}
