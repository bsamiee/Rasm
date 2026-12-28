using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnfoldingTests {
    [Fact]
    public async Task ACourseRunsRoundTheWholeWallAtItsOwnWidthAndHeight() {
        const double Unit = 1000d;
        using Mesh wall = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10 * Unit, 1 * Unit, 4 * Unit), 5, 2, 2);
        using UnfoldedMesh sheet = await RhinoHost.RunAsync(new Unfolding { Unit = Unit }.Run(ModelGrid.Model, wall));
        int[] upright = [.. Enumerable.Range(0, wall.Faces.Count).Where(face => Math.Abs(sheet.Frames[face].ZAxis.Z) < 0.5)];
        Assert.All(upright, face => Assert.Equal(1d, sheet.Frames[face].YAxis.Z, 1e-9));
        double[] along = [.. upright.SelectMany(face => Enumerable.Range(0, 4).Select(corner => sheet.Flat.Vertices.Point3dAt(sheet.Flat.Faces[face][corner]).X))];
        Assert.Equal(22d, along.Max() - along.Min(), 1e-6);
        double course = sheet.At(upright[0], new Point3d(0, 0, 1.5 * Unit)).Y;
        using LineCurve drawn = new(new Point3d(along.Min() + 0.25, course, 0), new Point3d(along.Max() - 0.25, course, 0));
        using Shapes<Curve> laid = await RhinoHost.RunAsync(sheet.Curves(ModelGrid.Model, [drawn]));
        Assert.Equal(21.5 * Unit, laid.Values.Sum(static curve => curve.GetLength()), ModelGrid.Model.Absolute * upright.Length);
        Assert.All(laid.Values, static curve => {
            BoundingBox box = curve.GetBoundingBox(accurate: true);
            Assert.Equal((1500d, 1500d), (Math.Round(box.Min.Z, 2), Math.Round(box.Max.Z, 2)));
        });
    }
}
