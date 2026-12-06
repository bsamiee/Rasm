using System.Globalization;
using System.Numerics;
using System.Xml.Linq;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ClfTests {

    // --- [READING]

    [Fact]
    public void ClfDecodesNoncommutingMatricesInDocumentOrder() {
        byte[] text = """
            <?xml version="1.0" encoding="UTF-8"?>
            <ProcessList id="ordered-matrices" compCLFversion="3">
                <Matrix inBitDepth="32f" outBitDepth="32f">
                    <Array dim="3 4">
                        2 1 0 1
                        0 1 -2 0.25
                        1 0 3 -0.5
                    </Array>
                </Matrix>
                <Matrix inBitDepth="32f" outBitDepth="32f">
                    <Array dim="3 3">
                        0 2 0
                        0 0 0.5
                        4 0 0
                    </Array>
                </Matrix>
            </ProcessList>
            """u8.ToArray();

        ColorTransform transform = (ColorTransform)LutFormat.Clf.Decode(text);

        Vector3 result = transform.Steps.Aggregate(new Vector3(0.25f, 0.5f, 0.75f),
            static (color, step) => Vector3.Transform(color, Assert.IsType<ColorTransform.Affine>(step).Matrix));
        Assert.Equal(new Vector3(-1.5f, 1f, 8f), result);
    }

    // --- [WRITING]

    [Fact]
    public async Task ClfEncodesMatrixBeforeRangeInProcessOrder() {
        ColorTransform transform = ColorTransform.Of([
            new ColorTransform.Affine(new Matrix4x4(
                0f, 0f, 4f, 0f,
                2f, 0f, 0f, 0f,
                0f, 0.5f, 0f, 0f,
                1f, -0.5f, 0.25f, 1f)),
            new ColorTransform.Range((0f, 0.125f), (1f, 0.75f), Clamps: false),
        ]);
        await using MemoryStream stream = new();
        Func<Stream, IO<Unit>> write = (Func<Stream, IO<Unit>>)LutFormat.Clf.Encode(transform, "matrix-then-range", new FileMetadata("Rasm.Imaging.Tests", DateTimeOffset.UnixEpoch, 72, Empty));
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await write(stream).RunAsync(cancellation);
        stream.Position = 0;
        XDocument xml = await XDocument.LoadAsync(stream, LoadOptions.None, cancellation);

        XElement root = Assert.IsType<XElement>(xml.Root);
        Assert.Equal("ProcessList", root.Name.LocalName);
        Assert.Collection(root.Elements(),
            static matrix => {
                Assert.Equal("Matrix", matrix.Name.LocalName);
                XElement array = Assert.IsType<XElement>(matrix.Element("Array"));
                XAttribute dimensions = Assert.IsType<XAttribute>(array.Attribute("dim"));
                Assert.Equal([3, 4], dimensions.Value.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)
                    .Select(static value => int.Parse(value, CultureInfo.InvariantCulture)));
                Assert.Equal([0f, 2f, 0f, 1f, 0f, 0f, 0.5f, -0.5f, 4f, 0f, 0f, 0.25f],
                    array.Value.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)
                        .Select(static value => float.Parse(value, CultureInfo.InvariantCulture)));
            },
            static range => {
                Assert.Equal("Range", range.Name.LocalName);
                Assert.Equal("noClamp", (string?)range.Attribute("style"));
                Assert.Equal(0.125f, (float?)range.Element("minOutValue"));
                Assert.Equal(0.75f, (float?)range.Element("maxOutValue"));
            });
    }
}
