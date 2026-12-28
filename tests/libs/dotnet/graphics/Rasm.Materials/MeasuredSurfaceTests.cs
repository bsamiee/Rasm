using System.Numerics;
using Rasm.Imaging.Pixels;
using Xunit;

using UnitsNet;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeasuredSurfaceTests {
    private static MeasuredSurface Measured(params Seq<(MaterialProperty Property, float[] Values)> planes)
        => new(Row(1f, 1f, 1f), Length.FromCentimeters(1), planes.Map(static plane => new MeasuredPlane(plane.Property, Row(plane.Values))).Strict());

    private static PixelFrame Row(params float[] values) => PixelFrame.Row([.. values.Select(static value => new Vector4(value))], new PixelContent.Values()).ThrowIfFail();

    private static float[] Values(MeasuredSurface surface, MaterialProperty property)
        => surface.Plane(property).Map(static plane => Enumerable.Range(0, plane.Size.Width).Select(index => plane[index].X).ToArray()).IfNone([]);

    [Fact]
    public void OnlyWhatAChangeMovesByMoreThanTheErrorIsNewAndWhatWasNotMeasuredAgainStays() {
        MeasuredSurface earlier = Measured((MaterialProperty.Visibility, [0.5f, 0.5f, float.MaxValue]), (MaterialProperty.Convexity, [3f, 2f, 1f]));
        MeasuredSurface after = Measured((MaterialProperty.Visibility, [0.53f, 0.55f, float.MaxValue])).After(earlier, static _ => 0.02f);

        Assert.Equal([0.5f, 0.55f, float.MaxValue], Values(after, MaterialProperty.Visibility));
        Assert.Equal([3f, 2f, 1f], Values(after, MaterialProperty.Convexity));
    }
}
