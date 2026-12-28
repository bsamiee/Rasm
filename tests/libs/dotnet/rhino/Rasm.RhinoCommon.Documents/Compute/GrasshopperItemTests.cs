using Rasm.RhinoCommon.Documents.Compute;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Compute;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GrasshopperItemTests {
    [Fact]
    public Task AnObjectReadsBackFromTheJsonRhinoWritesForAnOlderVersion()
        => RhinoHost.RunAsync(IO.lift(static () => {
            using LineCurve edge = new(Point3d.Origin, new Point3d(3d, 4d, 0d));

            GrasshopperItem sent = Assert.IsType<GrasshopperItem>(Assert.Single(GrasshopperTree.Of(edge).Wire("rail", 7, static _ => unit).ThrowIfFail().InnerTree["{0}"]));
            using LineCurve read = Assert.Single(GrasshopperTree.Of(sent).Values<LineCurve>().ThrowIfFail());

            Assert.Contains("\"archive3dm\":70", sent.Data, StringComparison.Ordinal);
            Assert.Equal(edge.Line, read.Line);
        }).OnMainThread);
}
