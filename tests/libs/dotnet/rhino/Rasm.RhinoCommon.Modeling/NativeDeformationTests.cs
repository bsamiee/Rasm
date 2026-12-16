#if !WINDOWS
using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class NativeDeformationTests {
    [Theory]
    [InlineData(1)]
    [InlineData(-1)]
    public async Task ReflectionKeepsTheHalfFacingTheNormalAndSelectsItsMirrorPartner(int direction) {
        using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(-1, 0, 0, 2, 1, 1), 3, 1, 1);
        using SubD source = SubD.CreateFromMesh(mesh);
        Plane mirror = new(Point3d.Origin, direction * Vector3d.XAxis);
        SubDEdit.Symmetric reflection = new(new SubDSymmetry.Reflection(mirror));
        Point3d[] primary = [.. source.Vertices.Select(static vertex => vertex.ControlNetPoint).Where(point => mirror.DistanceTo(point) > 0d)];
        await RhinoHost.RunAsync(RhinoHost.Bound(
            from result in use(reflection.Run(ModelGrid.Model, source).Bind(static shapes => shapes.Only))
            from state in SubDSymmetry.Of(result)
            let seed = result.Faces.OrderByDescending(face => mirror.DistanceTo(face.ControlNetCenterPoint)).First()
            from pair in SubDSymmetry.Sets(result, [seed.ComponentIndex()])
            from observation in IO.lift(() => {
                Assert.True(Assert.Single(state.ToSeq()).Holds);
                Transform flip = Transform.Mirror(mirror);
                Point3d[] actual = [.. result.Vertices.Select(static vertex => vertex.ControlNetPoint)];
                Assert.Equal(primary.Length, actual.Count(point => mirror.DistanceTo(point) < -ModelGrid.Model.Absolute));
                Assert.All(primary, point => {
                    Assert.Contains(point, actual);
                    Assert.Contains(flip * point, actual);
                });
                Assert.Equal(primary.Max(mirror.DistanceTo), actual.Max(mirror.DistanceTo), ModelGrid.Model.Absolute);
                Assert.Contains(seed.ComponentIndex(), pair);
                ComponentIndex partner = Assert.Single(pair, item => !item.Equals(seed.ComponentIndex()));
                Assert.Equal(ComponentIndexType.SubdFace, partner.ComponentIndexType);
                RhinoHost.PointsClose(flip * seed.ControlNetCenterPoint, result.Faces.Find(partner.Index).ControlNetCenterPoint, ModelGrid.Model.Absolute);
            })
            select unit));
    }

    [Fact]
    public async Task StairlikeFlowCarriesUprightsIntoTheTargetUpDirectionAcrossChangesInSlope() {
        using LineCurve rail = new(Point3d.Origin, new Point3d(12, 0, 0));
        using Curve rising = Curve.CreateInterpolatedCurve([new Point3d(0, 0, 0), new(3, 0.5, 0), new(6, 3, 0), new(9, 5.5, 0), new(12, 6, 0)], 3);
        Morph.Flow flow = new(rail, rising) { Stairlike = Some((Vector3d.ZAxis, Vector3d.YAxis)) };
        Seq<Point3d> posts = toSeq(Enumerable.Range(1, 11)).Bind(static x => Seq(new Point3d(x, 0, 0), new Point3d(x, 0, 2)));
        Seq<Point3d> moved = await RhinoHost.RunAsync(RhinoHost.Bound(flow.Points(ModelGrid.Model, posts)));
        Assert.Equal(posts.Count, moved.Count);
        Assert.All(moved.Chunk(2), post => {
            Assert.True(rising.ClosestPoint(post[0], out double at));
            RhinoHost.PointsClose(rising.PointAt(at), post[0], ModelGrid.Model.Absolute);
            Assert.InRange((post[1] - post[0] - 2d * Vector3d.YAxis).Length, 0d, ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public Task AnEditableCageBendsTheSameOrientedBoxAsItsQuadraticLattice()
        => ModelGrid.Fraction.Select(ModelGrid.Fraction, ModelGrid.Fraction).SampleAsync(static async (u, v, w) => {
            Plane axes = new(new Point3d(4, -3, 7), Vector3d.ZAxis, Vector3d.XAxis);
            Box box = new(axes, new Interval(-2, 6), new Interval(3, 7), new Interval(-5, 5));
            BezierVolume net = BezierVolume.Validated(2, 1, 1, toSeq(
                from t in Enumerable.Range(0, 2)
                from s in Enumerable.Range(0, 2)
                from r in Enumerable.Range(0, 3)
                let control = box.PointAt(r / 2d, s, t) + (r == 1 ? 2d : 0d) * axes.ZAxis
                select control.ToVector3D())).ThrowIfFail();
            Morph.Lattice lattice = new(box, net);
            CageDefinition cage = CageDefinition.From(box, net).ThrowIfFail();
            Point3d sample = box.PointAt(u, v, w);
            Point3d expected = sample + 4d * u * (1d - u) * axes.ZAxis;
            (Seq<Point3d> direct, Seq<Point3d> editable) = await RhinoHost.RunAsync(RhinoHost.Bound(
                from mapped in lattice.Points(ModelGrid.Model, [sample])
                from control in new CageControl.Volume(cage).Create()
                from moved in new Morph.Cage(new MorphCage.Control(control)).Points(ModelGrid.Model, [sample])
                select (mapped, moved)));
            RhinoHost.PointsClose(expected, Assert.Single(direct), ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(expected, Assert.Single(editable), ModelGrid.Model.Absolute);
        }, iter: 16);
}
#endif
