#if !WINDOWS
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
public sealed class CageControlTests {
    private static readonly Seq<(int R, int S, int T)> s_corners = toSeq(
        from t in Enumerable.Range(0, 2)
        from s in Enumerable.Range(0, 2)
        from r in Enumerable.Range(0, 2)
        select (r, s, t)).Strict();

    private static Box Cube => new(Plane.WorldXY, new BoundingBox(0, 0, 0, 10, 10, 10));

    [Fact]
    public Task RhinosControlMovesAPointToWhereItsLatticeDoes()
        => ModelGrid.Fraction.Select(ModelGrid.Fraction, ModelGrid.Fraction).SampleAsync(static async (u, v, w) => {
            CageLattice lattice = CageLattice.Around(Cube, (2, 4), (3, 5), (1, 3)).Bind(static rest => rest.Edited(
                ((1, 2, 1), new ControlPoint(rest.Control(1, 2, 1).ThrowIfFail().Location + 3d * Vector3d.YAxis, 2.5)),
                ((3, 4, 2), new Vector3d(-1d, 4d, 2d)))).ThrowIfFail();
            Point3d sample = Cube.PointAt(u, v, w);
            Seq<Point3d> hosted = await RhinoHost.RunAsync(RhinoHost.Bound(
                new CageControl(lattice).Create().Bind(control => new Morph.Cage(control).Points(ModelGrid.Model, [sample]))));
            RhinoHost.PointsClose(lattice.At(sample), Assert.Single(hosted), ModelGrid.Model.Absolute);
        }, iter: 16);

    [Fact]
    public async Task AControlReadBackKeepsEveryLocalizerWhetherOrNotRhinoStatesItsShape() {
        CageLattice lifted = CageLattice.Around(Cube, (1, 2), (1, 2), (1, 2))
            .Bind(static rest => rest.Edited(s_corners.Map(static at => (at, (ControlChange)(2d * Vector3d.ZAxis))))).ThrowIfFail();
        CageLocalizer sphere = new(new Point3d(5, 5, 5), SupportDistance: 4d, FalloffDistance: 4d);
        CageLocalizer box = new(new BoundingBox(4, 4, 4, 6, 6, 6), SupportDistance: 0.5, FalloffDistance: 0.5);
        Seq<Point3d> probes = [new(5, 5, 5), new(5, 5, 8), new(25, 5, 5)];
        (CageControl read, Seq<Point3d> both, Seq<Point3d> stated, Seq<Point3d> none) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from control in new CageControl(lifted) { Localizers = [sphere, box] }.Create()
            from state in CageControl.Read(control)
            let bare = state.Control.WithoutLocalizers()
            from everything in new Morph.Cage(state.Control).Points(ModelGrid.Model, probes)
            from decoded in new Morph.Cage(bare with { Localizers = state.Control.Localizers }).Points(ModelGrid.Model, probes)
            from unlimited in new Morph.Cage(bare).Points(ModelGrid.Model, probes)
            select (state.Control, everything, decoded, unlimited)));
        Assert.True(read.HasOpaqueLocalizers);
        Assert.Equal(sphere, Assert.Single(read.Localizers));
        Lifted([2d, 0d, 0d], both);
        Lifted([2d, 2d, 0d], stated);
        Lifted([2d, 2d, 2d], none);

        void Lifted(Seq<double> heights, Seq<Point3d> moved) => Assert.All(probes.Zip(heights).Zip(moved, static (row, at) => (Expected: row.First + row.Second * Vector3d.ZAxis, at)).AsEnumerable(),
            static pair => RhinoHost.PointsClose(pair.Expected, pair.at, ModelGrid.Model.Absolute));
    }

    [Fact]
    public async Task ACurveControlReadBackKeepsTheStretchOfItsGuideItWasMadeFor() {
        using LineCurve origin = new(Point3d.Origin, new Point3d(10, 0, 0));
        using LineCurve target = new(new Point3d(0, 0, 3), new Point3d(10, 0, 3));
        (Curve Origin, Curve Target) guides = (origin, target);
        Interval half = new(origin.Domain.Min, origin.Domain.Mid);
        Seq<Interval> read = await RhinoHost.RunAsync(RhinoHost.Bound(
            from control in new CageControl(guides) { Within = [half] }.Create()
            from state in Scopes.Acquired(CageControl.Read(control))
            select state.Control.Within));
        Assert.Equal(half, Assert.Single(read));
    }
}
#endif
