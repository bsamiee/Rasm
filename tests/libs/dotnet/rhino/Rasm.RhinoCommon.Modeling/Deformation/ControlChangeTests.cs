using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VertexAlignmentTests {
    [Fact]
    public Task AveragingMovesOnlyTheSelectedSeamToItsMidpoint()
        => Gen.Double[0.2d, 0.9d].SampleAsync(static async gap => {
            Point3d firstStart = Point3d.Origin;
            Point3d secondStart = new(0d, gap, 0d);
            Point3d firstSkipped = new(9d, 0d, 0d);
            Point3d secondSkipped = new(9d, gap, 0d);
            using PointCloud first = new([firstStart, firstSkipped]);
            using PointCloud second = new([secondSkipped, secondStart]);
            VertexAlignment align = new() {
                Distance = Some(1.5d * gap),
                Average = true,
                Vertices = [Seq(a: true, b: false), Seq(a: false, b: true)],
            };
            using AlignedShapes made = await RhinoHost.RunAsync(align.Run(ModelGrid.Model, [first, second]));
            Point3d midpoint = new(0d, gap / 2d, 0d);

            Assert.Collection(made.Values,
                value => {
                    PointCloud left = Assert.IsType<PointCloud>(value);
                    RhinoHost.PointsClose(midpoint, left[0].Location, ModelGrid.Model.Absolute);
                    Assert.Equal(firstSkipped, left[1].Location);
                },
                value => {
                    PointCloud right = Assert.IsType<PointCloud>(value);
                    RhinoHost.PointsClose(midpoint, right[1].Location, ModelGrid.Model.Absolute);
                    Assert.Equal(secondSkipped, right[0].Location);
                });
            Assert.Equal((firstStart, secondStart), (first[0].Location, second[1].Location));
        }, iter: 24);

    [Fact]
    public async Task AnIncompleteMaskNamesItsSubjectBeforeMovingAnyVertex() {
        using Point point = new(Point3d.Origin);
        using PointCloud cloud = new([new Point3d(0.1, 0, 0), new Point3d(3, 0, 0)]);
        VertexAlignment align = new() { Distance = Some(1d), Vertices = [Seq(value: true), Seq(value: true)] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(align.Run(ModelGrid.Model, [point, cloud]), RhinoReason.Mismatched);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(Point3d.Origin, point.Location);
    }

    [Fact]
    public async Task AlignmentRefusesASubdivisionMaskItCannotHonor() {
        using Mesh surface = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0d, 2d), new Interval(0d, 3d), 2, 2);
        using SubD subdivision = SubD.CreateFromMesh(surface);
        Assert.NotNull(subdivision);
        VertexAlignment align = new() {
            Distance = Some(1d),
            Vertices = [toSeq(Enumerable.Repeat(element: false, subdivision.Vertices.Count))],
        };

        Assert.Equal(Some(0), (await Expect.FailReasonAsync(align.Run(ModelGrid.Model, [subdivision]), RhinoReason.Unsupported)).Index);
    }
}

public sealed class SmoothingTests {
    [Fact]
    public async Task AnUnsetSmoothingFactorIsRefusedBeforeEditingTheCurve() {
        using PolylineCurve corner = new([Point3d.Origin, new(3, 0, 0), new(3, 2, 0)]);
        _ = await Expect.FailReasonAsync(new Smoothing(RhinoMath.UnsetValue).Curves.Run(corner), RhinoReason.OutOfRange);
    }
}
