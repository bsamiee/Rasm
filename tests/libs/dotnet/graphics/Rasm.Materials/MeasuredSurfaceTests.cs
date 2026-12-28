using System.Numerics;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Xunit;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeasuredSurfaceTests {
    private static MeasuredSurface Measured(params Seq<(material_property Property, float[] Values)> planes)
        => new(Row(1f, 1f, 1f), Length.FromCentimeters(1), planes.Map(static plane => new MeasuredPlane(plane.Property, Row(plane.Values))).Strict());

    private static PixelFrame Row(params float[] values) => PixelFrame.Row([.. values.Select(static value => new Vector4(value))], new PixelContent.Values()).ThrowIfFail();

    private static float[] Values(MeasuredSurface surface, material_property property)
        => surface.Plane(property).Map(static plane => Enumerable.Range(0, plane.Size.Width).Select(index => plane[index].X).ToArray()).IfNone([]);

    [Fact]
    public void OnlyWhatAChangeMovesByMoreThanTheErrorIsNewAndWhatWasNotMeasuredAgainStays() {
        MeasuredSurface earlier = Measured((material_property.visibility, [0.5f, 0.5f, float.MaxValue]), (material_property.convexity, [3f, 2f, 1f]));
        MeasuredSurface after = Measured((material_property.visibility, [0.53f, 0.55f, float.MaxValue])).After(earlier, static _ => 0.02f);

        Assert.Equal([0.5f, 0.55f, float.MaxValue], Values(after, material_property.visibility));
        Assert.Equal([3f, 2f, 1f], Values(after, material_property.convexity));
    }
}
