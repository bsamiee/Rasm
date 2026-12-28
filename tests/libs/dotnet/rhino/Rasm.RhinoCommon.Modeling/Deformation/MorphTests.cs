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

    // --- [COMPOSITION]

    [Fact]
    public Task NestedPointMorphsComposeInTheOrderTheyWereGiven()
        => ModelGrid.Point.Select(ModelGrid.Point).SampleAsync(static async (first, second) => {
            Morph morph = new Morph.Sequence([
                new Morph.Function(static p => new Point3d(p.X + 3d, p.Y - 7d, p.Z)),
                new Morph.Sequence([]),
                new Morph.Sequence([new Morph.Function(static p => new Point3d(2d * p.X, p.Y, -p.Z)), new Morph.Function(static p => new Point3d(p.X, p.Y + 2d, p.Z - 4d))]),
            ]);
            Seq<Point3d> result = await RhinoHost.RunAsync(morph.With(ModelGrid.Model, prepared => prepared.Points([first, second])));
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
        _ = await Expect.FailReasonAsync(mapping.With(ModelGrid.Model, static prepared => prepared.Points([Point3d.Origin, new(2, 1, 0)])), RhinoReason.Invalid);
    }

    // --- [PLANES]

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(2)]
    public async Task ATwistTurnsPlanesAboutItsAxisAndReportsTheFirstMalformedOne(int bad) {
        Plane plane = new(new Point3d(3, 0, 1), Vector3d.XAxis, Vector3d.YAxis);
        Morph.Twist twist = new(new Line(Point3d.Origin, new Point3d(0, 0, 2)), double.Pi);
        Seq<Plane> turned = await RhinoHost.RunAsync(twist.With(ModelGrid.Model, prepared => prepared.Planes([plane, plane, plane])));
        Assert.Equal(3, turned.Count);
        Assert.All(turned, static moved => RhinoHost.PointsClose(new Point3d(0, 3, 1), moved.Origin, 1e-6));
        Seq<Plane> malformed = toSeq(Enumerable.Range(0, 3)).Map(at => at == bad ? default : plane);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(twist.With(ModelGrid.Model, prepared => prepared.Planes(malformed)), RhinoReason.Invalid);
        Assert.Equal(Some(bad), fault.Index);
    }

    // --- [RAIL_FLOW]

    [Fact]
    public async Task OffsetsStayPerpendicularWhileRailFlowTurnsThroughItsStations() {
        using LineCurve source = new(Point3d.Origin, new Point3d(60d, 0d, 0d)) { Domain = new Interval(-9d, 17d) };
        using Curve target = Curve.CreateInterpolatedCurve(Enumerable.Range(0, 33)
            .Select(static i => new Point3d(10d * double.CosPi(i / 8d), 10d * double.SinPi(i / 8d), i / 2d)), degree: 3);
        Assert.NotNull(target);
        target.Domain = new Interval(20d, 77d);
        Morph morph = new Morph.Along(source, new Rail.Roadlike(target, Vector3d.ZAxis), new Spacing.Count(9));
        Seq<Point3d> moved = await RhinoHost.RunAsync(morph.With(ModelGrid.Model, prepared =>
            prepared.Points(toSeq(Enumerable.Range(0, 601)).Map(static step => new Point3d(step / 10d, 2d, 1d)))));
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
    public async Task StairlikeFlowCarriesUprightsIntoTheTargetUpDirectionAcrossChangesInSlope() {
        using LineCurve rail = new(Point3d.Origin, new Point3d(12, 0, 0));
        using Curve rising = Curve.CreateInterpolatedCurve([new Point3d(0, 0, 0), new(3, 0.5, 0), new(6, 3, 0), new(9, 5.5, 0), new(12, 6, 0)], 3);
        Assert.NotNull(rising);
        Morph.Flow flow = new(rail, rising) { Stairlike = Some((Vector3d.ZAxis, Vector3d.YAxis)) };
        Seq<Point3d> posts = toSeq(Enumerable.Range(1, 11)).Bind(static x => Seq(new Point3d(x, 0, 0), new Point3d(x, 0, 2)));
        Seq<Point3d> moved = await RhinoHost.RunAsync(RhinoHost.Bound(flow.With(ModelGrid.Model, prepared => prepared.Points(posts))));
        Assert.Equal(posts.Count, moved.Count);
        Assert.All(moved.Chunk(2), post => {
            Assert.True(rising.ClosestPoint(post[0], out double at));
            RhinoHost.PointsClose(rising.PointAt(at), post[0], ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(post[0] + 2d * Vector3d.YAxis, post[1], ModelGrid.Model.Absolute);
        });
    }
#endif
}
