#if !WINDOWS
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
public sealed class CageControlTests {
    private static Box Cube => new(Plane.WorldXY, new BoundingBox(0, 0, 0, 10, 10, 10));

    [Fact]
    public Task RhinosControlMovesAPointToWhereItsLatticeDoes()
        => ModelGrid.Fraction.Select(ModelGrid.Fraction, ModelGrid.Fraction).SampleAsync(static async (u, v, w) => {
            CageLattice lattice = CageLattice.Around(Cube, (2, 4), (3, 5), (1, 3)).Bind(static rest => rest.Edited(
                ((1, 2, 1), new ControlPoint(rest.Control(1, 2, 1).ThrowIfFail().Location + 3d * Vector3d.YAxis, 2.5)),
                ((3, 4, 2), new Vector3d(-1d, 4d, 2d)))).ThrowIfFail();
            Point3d sample = Cube.PointAt(u, v, w);
            Seq<Point3d> hosted = await RhinoHost.RunAsync(RhinoHost.Bound(
                new Morph.Cage(lattice).Control(ModelGrid.Model).Bind(control => new Morph.Cage(control).With(ModelGrid.Model, prepared => prepared.Points([sample])))));
            RhinoHost.PointsClose(lattice.At(sample), Assert.Single(hosted), ModelGrid.Model.Absolute);
        }, iter: 16);

    [Fact]
    public async Task AControlReadBackIsStillHeldByALocalizerWhoseShapeRhinoDoesNotState() {
        CageLattice lifted = CageLattice.Around(Cube, (1, 2), (1, 2), (1, 2)).Bind(static rest => rest.Edited(toSeq(
            from t in Enumerable.Range(0, 2)
            from s in Enumerable.Range(0, 2)
            from r in Enumerable.Range(0, 2)
            select ((r, s, t), (ControlChange)(2d * Vector3d.ZAxis))))).ThrowIfFail();
        CageLocalizer sphere = new(SupportDistance: 4d, FalloffDistance: 4d, new Point3d(5, 5, 5));
        CageLocalizer box = new(SupportDistance: 0.5, FalloffDistance: 0.5, new BoundingBox(4, 4, 4, 6, 6, 6));
        (Morph.Cage read, Seq<Point3d> moved) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from control in new Morph.Cage(lifted) { Localizers = [sphere, box] }.Control(ModelGrid.Model)
            from state in Morph.Cage.Read(control)
            from points in state.Cage.With(ModelGrid.Model, prepared => prepared.Points([new Point3d(5, 5, 5), new Point3d(5, 5, 8)]))
            select (state.Cage, points)));
        Assert.True(read.HasOpaqueLocalizers);
        Assert.Equal(sphere, Assert.Single(read.Localizers));
        Assert.Collection(moved,
            static inBoth => RhinoHost.PointsClose(new Point3d(5, 5, 7), inBoth, ModelGrid.Model.Absolute),
            static pastTheBox => RhinoHost.PointsClose(new Point3d(5, 5, 8), pastTheBox, ModelGrid.Model.Absolute));
    }

    [Fact]
    public async Task ACurveControlReadBackKeepsTheStretchOfItsGuideItWasMadeFor() {
        using LineCurve origin = new(Point3d.Origin, new Point3d(10, 0, 0));
        using LineCurve target = new(new Point3d(0, 0, 3), new Point3d(10, 0, 3));
        (Curve Origin, Curve Target) guides = (origin, target);
        Interval half = new(origin.Domain.Min, origin.Domain.Mid);
        Seq<Interval> read = await RhinoHost.RunAsync(RhinoHost.Bound(
            from control in new Morph.Cage(guides) { Within = [half] }.Control(ModelGrid.Model)
            from state in Morph.Cage.Read(control)
            select state.Cage.Within));
        Assert.Equal(half, Assert.Single(read));
    }
}
#endif
