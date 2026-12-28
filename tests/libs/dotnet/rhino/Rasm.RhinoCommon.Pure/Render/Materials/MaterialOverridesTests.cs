using System.Numerics;
using Rasm.Imaging.Shading;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render.Materials;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialOverridesTests {
    [Fact]
    public void StrokesOfOneFieldReachItsRowsAsSeparatePathsInMetersOfTheMaterial() {
        const string Repair = "Repoint strokes";
        StrokePoint start = new(new Point3d(1, 0, 1), -Vector3d.YAxis, 0.2, 1d);
        SurfaceStroke run = new(Guid.NewGuid(), [start, start with { At = new Point3d(3, 0, 1), Pressure = 0.5 }]);
        SurfaceStroke dab = new(Guid.NewGuid(), [start]);

        HashMap<string, Seq<field_waypoint>> formed = new MaterialOverrides(MaterialSeed.Of([])).Paint(Repair, run).Paint(Repair, dab).Painted(static at => new Vector3((float)at.X, (float)-at.Z, (float)-at.Y) / 2f);

        Seq<field_waypoint> rows = Assert.Single(formed.AsIterable()).Value;
        Assert.Equal<(uint, float, float)>([(uint.MaxValue, 0.5f, 1f), (0u, 1.5f, 0.5f), (uint.MaxValue, 0.5f, 1f), (2u, 0.5f, 1f)], rows.Map(static row => (row.from, row.position.X, row.pressure)));
        Assert.All(rows, static row => Assert.Equal(0.05f, row.width, 6));
        Assert.All(rows, static row => Assert.Equal(1f, row.facing.Z, 6));
    }
}
