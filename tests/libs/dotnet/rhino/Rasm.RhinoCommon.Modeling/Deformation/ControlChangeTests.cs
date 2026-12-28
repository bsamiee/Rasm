using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VertexAlignmentTests {
    [Fact]
    public async Task AveragingMovesOnlyTheChosenVerticesToTheirMidpoint() {
        using PointCloud first = new([Point3d.Origin, new Point3d(9, 0, 0)]);
        using PointCloud second = new([new Point3d(9, 0.4, 0), new Point3d(0, 0.4, 0)]);
        VertexAlignment align = new() { Distance = Some(0.5d), Average = true, Vertices = [Seq(a: true, b: false), Seq(a: false, b: true)] };
        using AlignedShapes made = await RhinoHost.RunAsync(align.Run(ModelGrid.Model, [first, second]));
        Point3d[] expected = [new(0, 0.2, 0), new(9, 0, 0), new(9, 0.4, 0), new(0, 0.2, 0)];
        Assert.Equal(expected, made.Values.Bind(static cloud => toSeq(Assert.IsType<PointCloud>(cloud).GetPoints())),
            static (wanted, moved) => wanted.DistanceTo(moved) <= ModelGrid.Model.Absolute);
        Assert.Equal(Point3d.Origin, first[0].Location);
    }

    [Fact]
    public async Task ASelectionRhinoWouldIgnoreOnASubDIsRefused() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 2), new Interval(0, 3), 2, 2);
        using SubD cage = SubD.CreateFromMesh(sheet);
        Assert.NotNull(cage);
        VertexAlignment align = new() { Distance = Some(1d), Vertices = [toSeq(Enumerable.Repeat(element: false, cage.Vertices.Count))] };
        _ = await Expect.FailReasonAsync(align.Run(ModelGrid.Model, [cage]), RhinoReason.Unsupported);
    }
}
