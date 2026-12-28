using CsCheck;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CrossingTests {

    // --- [CURVES]

    [Fact]
    public Task BoxCrossingKeepsEachPointPairedWithItsCurveParameter()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (x, y, z) => {
            using Brep box = Assert.IsType<Brep>(new BoundingBox(0, 0, 0, x, y, z).ToBrep());
            using LineCurve through = new(new Point3d(-x, y / 3d, z / 4d), new Point3d(2d * x, y / 3d, z / 4d)) { Domain = new Interval(-7, 5) };
            using CrossingShapes crossed = await RhinoHost.RunAsync(new Crossing(box).Run(ModelGrid.Model, through));
            Assert.All(crossed.Contacts, static hit => Assert.NotEqual(Some(ContactKind.Overlap), hit.Kind));
            Assert.Collection(crossed.Contacts.Map(static hit => (At: Assert.Single(hit.Span.ToSeq()).T0, hit.Start)).OrderBy(static hit => hit.At),
                entry => {
                    Assert.Equal(-3d, entry.At, 4d * ModelGrid.Model.Absolute / x);
                    RhinoHost.PointsClose(new Point3d(0, y / 3d, z / 4d), entry.Start, ModelGrid.Model.Absolute);
                },
                exit => {
                    Assert.Equal(1d, exit.At, 4d * ModelGrid.Model.Absolute / x);
                    RhinoHost.PointsClose(new Point3d(x, y / 3d, z / 4d), exit.Start, ModelGrid.Model.Absolute);
                });
        });

    [Fact]
    public async Task AnOverlapKeepsBothParameterDomainsAndIsNearestOnlyInsideItsSpan() {
        using LineCurve first = new(new Line(Point3d.Origin, new Point3d(10, 0, 0)), 7d, 27d);
        using LineCurve second = new(new Line(new Point3d(2, 0, 0), new Point3d(8, 0, 0)), -9d, -3d);
        using CrossingShapes met = await RhinoHost.RunAsync(new Crossing(second).Run(ModelGrid.Model, first));
        using CrossingShapes before = await RhinoHost.RunAsync(new Crossing(second) { Within = (Some(new Interval(7, 10)), None) }.Run(ModelGrid.Model, first));
        using CrossingShapes inside = await RhinoHost.RunAsync(new Crossing(second) { Within = (Some(new Interval(16, 18)), None) }.Run(ModelGrid.Model, first));
        Point3d query = new(5, 1, 0);
        _ = Expect.FailedReason(before.Nearest(query), RhinoReason.Missing);
        Assert.All(Seq(double.NaN, double.PositiveInfinity, RhinoMath.UnsetValue), x => Expect.FailedReason(met.Nearest(new Point3d(x, 1, 0)), RhinoReason.Invalid));
        Contact shared = met.Nearest(query).ThrowIfFail().Contact;
        Interval own = Assert.Single(shared.Span.ToSeq());
        Interval other = Assert.IsType<Interval>(Assert.Single(shared.OnOther.ToSeq()).Value);
        Assert.Equal(11d, own.T0, ModelGrid.Model.Absolute);
        Assert.Equal(23d, own.T1, ModelGrid.Model.Absolute);
        Assert.Equal(-9d, other.T0, ModelGrid.Model.Absolute);
        Assert.Equal(-3d, other.T1, ModelGrid.Model.Absolute);
        Contact held = Assert.Single(inside.Contacts);
        Interval part = Assert.Single(held.Span.ToSeq());
        Assert.Equal(Some(ContactKind.Overlap), held.Kind);
        Assert.Same(held, inside.Nearest(query).ThrowIfFail().Contact);
        Assert.Equal(16d, part.T0, ModelGrid.Model.Absolute);
        Assert.Equal(18d, part.T1, ModelGrid.Model.Absolute);
    }

    // --- [SURFACES]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task APlaneCrossingATrimmedFaceStopsAtBothSidesOfTheHoleInEitherOperandOrder(bool reverse) {
        using ArcCurve outer = new(new Circle(Plane.WorldXY, 5d));
        using ArcCurve hole = new(new Circle(Plane.WorldXY, 2d));
        using Brep annulus = Assert.Single(Brep.CreatePlanarBreps([outer, hole], ModelGrid.Model.Absolute));
        using PlaneSurface cutter = new(Plane.WorldYZ, new Interval(-8, 8), new Interval(-3, 3));
        BrepFace face = Assert.Single(annulus.Faces);
        using CrossingShapes result = await RhinoHost.RunAsync(new Crossing(reverse ? (Operand)face : cutter).Run(ModelGrid.Model, reverse ? (Operand)cutter : face));
        Assert.Collection(result.Values.OrderBy(static curve => curve.GetBoundingBox(accurate: true).Min.Y),
            static negative => {
                Assert.Equal(3d, negative.GetLength(), ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(0, -3.5, 0), negative.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute);
            },
            static positive => {
                Assert.Equal(3d, positive.GetLength(), ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(0, 3.5, 0), positive.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute);
            });
    }

    // --- [MESHES]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task BetweenMeshPairsPreserveTheTwoSetsIndexSpaces(bool overlaps) {
        using Mesh first = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 10, 10), 1, 1, 1);
        Assert.NotNull(first);
        using Mesh crossing = Mesh.CreateFromBox(new BoundingBox(5, 4, 3, 15, 14, 13), 1, 1, 1);
        Assert.NotNull(crossing);
        using Mesh apart = Mesh.CreateFromBox(new BoundingBox(30, 30, 30, 40, 40, 40), 1, 1, 1);
        Assert.NotNull(apart);
        using Mesh contained = Mesh.CreateFromBox(new BoundingBox(1, 1, 1, 2, 2, 2), 1, 1, 1);
        Assert.NotNull(contained);
        Contact pair = Assert.Single(await RhinoHost.RunAsync(new Crossing(Seq(crossing, contained)) { Overlaps = overlaps }.Pairs(ModelGrid.Model, Seq(apart, first))));
        Assert.Equal((1, 0), (pair.Subject, pair.Other));
    }

    [Fact]
    public Task OneFoldedMeshReportsTheEntireSegmentWhereItsTwoSheetsCross()
        => Gen.Int[1, 4].Select(Gen.Int[2, 6]).SampleAsync(static async (x, reach) => {
            using Mesh folded = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(-5, 5), new Interval(-reach, reach), 1, 1);
            using Mesh upright = Mesh.CreateFromPlane(new Plane(new Point3d(x, 0, 0), Vector3d.YAxis, Vector3d.ZAxis), new Interval(-9, 9), new Interval(-3, 3), 1, 1);
            folded.Append(upright);
            using CrossingShapes crossing = await RhinoHost.RunAsync(new Crossing().Run(ModelGrid.Model, folded));
            BoundingBox span = crossing.Values.Fold(BoundingBox.Empty, static (box, line) => BoundingBox.Union(box, line.GetBoundingBox(accurate: true)));
            Assert.DoesNotContain(crossing.Contacts, static contact => contact.Kind == ContactKind.Overlap);
            Assert.Equal(2d * reach, crossing.Values.Sum(static line => line.GetLength()), ModelGrid.Model.MeshIntersection);
            RhinoHost.PointsClose(new Point3d(x, -reach, 0), span.Min, ModelGrid.Model.MeshIntersection);
            RhinoHost.PointsClose(new Point3d(x, reach, 0), span.Max, ModelGrid.Model.MeshIntersection);
        }, iter: 12);

    [Fact]
    public async Task ARepeatedMeshCannotClashWithItselfOrDuplicateAnotherContact() {
        using Mesh first = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 10, 10), 1, 1, 1);
        Assert.NotNull(first);
        using Mesh crossing = Mesh.CreateFromBox(new BoundingBox(5, 4, 3, 15, 14, 13), 1, 1, 1);
        Assert.NotNull(crossing);
        Contact clash = Assert.Single(await RhinoHost.RunAsync(new Crossing().Pairs(ModelGrid.Model, Seq(first, crossing, first), clearance: 0.1d, most: 8)));
        Assert.Equal([0, 1], new[] { clash.Subject, clash.Other }.Order());
    }
}
