#if !WINDOWS
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
#endif
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MorphTests {
    private static readonly Morph s_quarterTurn = new Morph.Sequence([
        new Morph.Function(static point => point + 5d * Vector3d.ZAxis),
        new Morph.Twist(new Line(Point3d.Origin, new Point3d(0, 0, 10)), double.Pi),
        new Morph.Function(static point => new Point3d(2d * point.X, point.Y, point.Z)),
    ]);

    // --- [COMPOSITION]

    [Fact]
    public Task NestedPointMorphsComposeInTheOrderTheyWereGiven()
        => ModelGrid.Point.Select(ModelGrid.Point).SampleAsync(static async (first, second) => {
            Morph morph = new Morph.Sequence([
                new Morph.Function(static p => new Point3d(p.X + 3d, p.Y - 7d, p.Z)),
                new Morph.Sequence([]),
                new Morph.Sequence([new Morph.Function(static p => new Point3d(2d * p.X, p.Y, -p.Z)), new Morph.Function(static p => new Point3d(p.X, p.Y + 2d, p.Z - 4d))]),
            ]);
            Seq<Point3d> result = await RhinoHost.RunAsync(morph.Points(ModelGrid.Model, [first, second]));
            Point3d[] expected = [new(2d * first.X + 6d, first.Y - 5d, -first.Z - 4d), new(2d * second.X + 6d, second.Y - 5d, -second.Z - 4d)];
            Assert.Equal(expected.Length, result.Count);
            Assert.All(result.AsEnumerable().Zip(expected), static pair => RhinoHost.PointsClose(pair.Second, pair.First, RhinoMath.SqrtEpsilon));
        });

    [Fact]
    public async Task AFailedMiddleMappingCannotBeHiddenByALaterConstantMap() {
        Morph.Sequence mapping = new([
            new Morph.Function(static point => point + Vector3d.XAxis),
            new Morph.Function(static point => point.X is 3d ? Point3d.Unset : point),
            new Morph.Function(static _ => Point3d.Origin),
        ]);
        _ = await Expect.FailReasonAsync(mapping.Points(ModelGrid.Model, [Point3d.Origin, new(2, 1, 0)]), RhinoReason.Invalid);
    }

    [Fact]
    public async Task AnAuthorsMappingRunsBetweenRhinosMorphsInTheOrderGiven()
        => RhinoHost.PointsClose(new Point3d(-8, 3, 5), Assert.Single(await RhinoHost.RunAsync(s_quarterTurn.Points(ModelGrid.Model, [new Point3d(3, 4, 0)]))), ModelGrid.Model.Absolute);

    // --- [PIECES]

    [Theory]
    [InlineData(PieceFit.Stretched, 2.988763)]
    [InlineData(PieceFit.Sized, 1.996668)]
    [InlineData(PieceFit.Rigid, 2d)]
    public async Task ATileOnAStretchedBarrelTakesItsShareKeepsItsSizeOrStaysRigid(PieceFit fit, double chord) {
        const double radius = 10d;
        Morph barrel = new Morph.Function(static point => {
            (double sin, double cos) = double.SinCos(1.5 * point.X / radius);
            return new Point3d((radius + point.Z) * sin, point.Y, (radius + point.Z) * cos);
        });
        using Mesh tile = Mesh.CreateFromPlane(new Plane(new Point3d(4, 1, 0), Vector3d.ZAxis), new Interval(-1, 1), new Interval(-1, 1), 1, 1);
        using Shapes<Mesh> laid = await RhinoHost.RunAsync(barrel.Copies(ModelGrid.Model, Seq(tile), fit));
        Mesh placed = Assert.Single(laid.Values);
        Point3d[] flat = tile.Vertices.ToPoint3dArray();
        Assert.Equal(chord, Apart(new Point3d(3, 0, 0), new Point3d(5, 0, 0)), ModelGrid.Model.Absolute);
        Assert.Equal(2d, Apart(new Point3d(3, 0, 0), new Point3d(3, 2, 0)), ModelGrid.Model.Absolute);

        double Apart(Point3d from, Point3d to) => placed.Vertices.Point3dAt(System.Array.IndexOf(flat, from)).DistanceTo(placed.Vertices.Point3dAt(System.Array.IndexOf(flat, to)));
    }

    // --- [RAIL_FLOW]

    [Fact]
    public async Task OffsetsStayPerpendicularWhileRailFlowTurnsThroughItsStations() {
        using LineCurve source = new(Point3d.Origin, new Point3d(60d, 0d, 0d)) { Domain = new Interval(-9d, 17d) };
        using Curve target = Curve.CreateInterpolatedCurve(Enumerable.Range(0, 33)
            .Select(static i => new Point3d(10d * double.CosPi(i / 8d), 10d * double.SinPi(i / 8d), i / 2d)), degree: 3);
        Assert.NotNull(target);
        target.Domain = new Interval(20d, 77d);
        Morph morph = new Morph.Along(new Rail(source), new Rail(target) { Alignment = new Alignment.Roadlike(Vector3d.ZAxis) }, new Spacing.Count(9));
        Seq<Point3d> moved = await RhinoHost.RunAsync(morph.Points(ModelGrid.Model, toSeq(Enumerable.Range(0, 601)).Map(static step => new Point3d(step / 10d, 2d, 1d))));
        Assert.Equal(601, moved.Count);
        Assert.All(moved, (point, index) => {
            Assert.True(target.NormalizedLengthParameter(index / 600d, out double t));
            Vector3d radial = point - target.PointAt(t);
            Assert.Equal(double.Sqrt(5d), radial.Length, ModelGrid.Model.Absolute);
            Assert.Equal(0d, radial * target.TangentAt(t), ModelGrid.Model.Absolute);
        });
        double[] steps = [.. moved.Zip(moved.Tail, static (from, to) => from.DistanceTo(to))];
        Assert.InRange(steps.Max(), 0d, 2d * steps.Average());
    }

#if !WINDOWS
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task AChainJoinedInRhinoMatchesTheManagedOneAndReportsTheAuthorsOwnFailure() {
        FormatException cause = new();
        Morph failing = new Morph.Sequence([s_quarterTurn, new Morph.Function(point => point.X > 0d ? throw cause : point)]);
        Seq<Point3d> kept = await RhinoHost.RunAsync(RhinoHost.Bound(failing.Points(ModelGrid.Model, [new Point3d(3, 4, 0)])));
        RhinoHost.PointsClose(new Point3d(-8, 3, 5), Assert.Single(kept), ModelGrid.Model.Absolute);
        Fin<Seq<Point3d>> refused = await RhinoHost.RunSafeAsync(RhinoHost.Bound(failing.Points(ModelGrid.Model, [new Point3d(3, 4, 0), new Point3d(3, -4, 0)])));
        Assert.Same(cause, refused.RequireFailure().ToException());
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task StairlikeFlowCarriesUprightsIntoTheTargetUpDirectionAcrossChangesInSlope() {
        using LineCurve rail = new(Point3d.Origin, new Point3d(12, 0, 0));
        using Curve rising = Curve.CreateInterpolatedCurve([new Point3d(0, 0, 0), new(3, 0.5, 0), new(6, 3, 0), new(9, 5.5, 0), new(12, 6, 0)], 3);
        Assert.NotNull(rising);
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
#endif
}
