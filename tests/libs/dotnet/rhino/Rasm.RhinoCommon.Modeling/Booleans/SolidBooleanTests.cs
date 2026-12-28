using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Booleans;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Booleans;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SolidBooleanTests {

    // --- [UNIONS]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public Task EachUnionedRegionNamesExactlyTheOperandsItCovers(bool planar)
        => ModelGrid.Frame.Select(Gen.Int[2, 4]).SampleAsync(async (placement, count) => {
            Seq<Interval> spans = toSeq(Enumerable.Range(0, 2 * count))
                .Map(static index => index % 2 * 100 + index / 2 * 3)
                .Map(static start => new Interval(start, start + 4))
                .Strict();
            Interval depth = new(0d, 5d);
            using Shapes<Brep> operands = new(spans.Map(span => {
                using PlaneSurface patch = new(placement, span, depth);
                return Assert.IsType<Brep>(planar ? patch.ToBrep() : new Box(placement, span, depth, new Interval(0d, 2d)).ToBrep());
            }).Strict());
            using Shapes<Brep> regions = await RhinoHost.RunAsync(
                new SolidBoolean(SetOperation.Union) { Planar = planar ? Some(placement) : None }
                    .Run(ModelGrid.Model, new Operands<Brep>(operands.Values.Take(count), operands.Values.Skip(count))));
            Assert.Equal(2, regions.Values.Count);
            Assert.Equal(2, regions.Sources.Count);
            Assert.All(regions.Values.Map(static (brep, index) => (Brep: brep, Index: index, brep.GetBoundingBox(accurate: true).Center))
                .OrderBy(row => (row.Center - placement.Origin) * placement.XAxis), (row, side) => {
                    double length = 3d * count + 1d;
                    Point3d center = placement.PointAt(100d * side + length / 2d, depth.Mid, planar ? 0d : 1d);
                    RhinoHost.PointsClose(center, row.Center, ModelGrid.Model.Absolute);
                    Assert.Equal(length * depth.Length * (planar ? 1d : 2d), planar ? row.Brep.GetArea() : row.Brep.GetVolume(), ModelGrid.Model.Absolute);
                    Assert.Equal(Enumerable.Range(0, count).Select(step => 2 * step + side), regions.Sources[row.Index].Order());
                });
        }, iter: 10);

    [Fact]
    public async Task ParallelStripsWithOverlappingBoundsKeepSeparateOwners() {
        Plane plane = new(Point3d.Origin, new Vector3d(1, 1, 0), new Vector3d(-1, 1, 0));
        using PlaneSurface lower = new(plane, new Interval(-10, 10), new Interval(0, 1));
        using PlaneSurface upper = new(plane, new Interval(-10, 10), new Interval(2, 4));
        using Brep narrow = lower.ToBrep();
        Assert.NotNull(narrow);
        using Brep wide = upper.ToBrep();
        Assert.NotNull(wide);
        using Shapes<Brep> regions = await RhinoHost.RunAsync(new SolidBoolean(SetOperation.Union) { Planar = plane }
            .Run(ModelGrid.Model, new Operands<Brep>([narrow, wide])));
        Assert.Equal([Seq(0), Seq(1)], regions.Values.Index().OrderBy(static pair => pair.Item.GetArea()).Select(pair => regions.Sources[pair.Index]));
    }

    [Theory]
    [InlineData(true, 2)]
    [InlineData(false, 0)]
    public Task ASheetEndingInsideABlockIsRefusedWhereItEndsWhileAnotherBlockIsReturned(bool united, int refused)
        => ModelGrid.Point.Select(Gen.Int[2, 12]).SampleAsync(async (origin, size) => {
            Vector3d extent = new(size, size, size);
            using Brep block = new Box(new BoundingBox(origin, origin + extent)).ToBrep();
            Assert.NotNull(block);
            Point3d away = origin + 3d * size * Vector3d.XAxis;
            using Brep other = new Box(new BoundingBox(away, away + extent)).ToBrep();
            Assert.NotNull(other);
            Point3d first = origin + new Vector3d(size / 2d, size / 4d, size);
            Point3d last = first + size / 2d * Vector3d.YAxis;
            Vector3d rise = size / 2d * Vector3d.ZAxis;
            using Brep sheet = Brep.CreateFromCornerPoints(first - rise, last - rise, last + rise, first + rise, ModelGrid.Model.Absolute);
            using SolidBooleanShapes made = await RhinoHost.RunAsync(new SolidBoolean(united ? SetOperation.Union : SetOperation.Difference)
                .Attempt(ModelGrid.Model, new Operands<Brep>([block, other], Seq(sheet))));
            Assert.Empty(Assert.Single(made.Pieces, static piece => piece.Sources == Seq(1)).Cutters);
            Error refusal = Assert.Single(made.Refused, row => row.At == Seq(refused)).Error;
            Assert.Equal(united ? Seq<Seq<int>>() : Seq(Seq(0)), toSeq(refusal.Findings.OfType<Finding.FailedCutters>()).Map(static failed => failed.Inputs));
            Finding.Located location = Assert.Single(Expect.FailedReason(Fin.Fail<Unit>(refusal), RhinoReason.Declined).Findings.OfType<Finding.Located>());
            Assert.Equal(DefectKind.NakedEdges, location.Kind);
            Assert.Collection(location.At.OrderBy(static point => point.Y),
                point => RhinoHost.PointsClose(first, point, ModelGrid.Model.Absolute),
                point => RhinoHost.PointsClose(last, point, ModelGrid.Model.Absolute));
        }, iter: 12);

    [Fact]
    public async Task PlanarBooleansCannotSilentlyIgnoreNonManifoldMode() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 2));
        using Brep sheet = surface.ToBrep();
        Assert.NotNull(sheet);
        SolidBoolean union = new(SetOperation.Union) { Planar = Some(Plane.WorldXY), ManifoldOnly = false };
        _ = await Expect.FailReasonAsync(union.Run(ModelGrid.Model, new Operands<Brep>([sheet])), RhinoReason.Unsupported);
    }

    // --- [PARTITIONS]

    [Fact]
    public async Task CuttingAwayAnEntireWorkpieceLeavesTheOtherPiecesWithTheirOriginalOwner() {
        using Brep erased = new Box(new BoundingBox(1, 6, 1, 2, 7, 2)).ToBrep();
        Assert.NotNull(erased);
        using Brep wall = new Box(new BoundingBox(-5, -1, 0, 8, 4, 3)).ToBrep();
        Assert.NotNull(wall);
        using Brep cutter = new Box(new BoundingBox(0, -2, -1, 3, 8, 4)).ToBrep();
        Assert.NotNull(cutter);
        using SolidBooleanShapes result = await RhinoHost.RunAsync(new SolidBoolean(SetOperation.Difference)
            .Run(ModelGrid.Model, new Operands<Brep>([erased, wall], Seq(cutter))));
        Assert.Equal(Seq(Seq(1), Seq(1)), result.Sources);
        Assert.Equal(Seq(Seq(0), Seq(0)), result.Pieces.Map(static piece => piece.Cutters));
        Assert.Equal(Seq(0), Assert.Single(result.Findings.OfType<Finding.Unused>()).Inputs);
        Assert.Equal(2, result.Values.Count);
        Assert.All(result.Values.OrderBy(static piece => piece.GetBoundingBox(accurate: true).Min.X), static (piece, at) => {
            using VolumeMassProperties? mass = VolumeMassProperties.Compute(piece);
            Assert.NotNull(mass);
            Assert.Equal(75d, mass.Volume, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(at is 0 ? -2.5d : 5.5d, 1.5d, 1.5d), mass.Centroid, ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task AnInvalidBodyRefusesItsOwnPlaceAndAnInvalidCutterTheWorkpiecesItReaches() {
        using Brep left = new Box(new BoundingBox(0, 0, 0, 4, 2, 2)).ToBrep();
        Assert.NotNull(left);
        using Brep broken = new Box(new BoundingBox(10, 0, 0, 14, 2, 2)).ToBrep();
        Assert.NotNull(broken);
        using Brep right = new Box(new BoundingBox(20, 0, 0, 24, 2, 2)).ToBrep();
        Assert.NotNull(right);
        using Brep cutter = new Box(new BoundingBox(-1, -1, 1, 25, 3, 3)).ToBrep();
        Assert.NotNull(cutter);
        _ = broken.Faces.Add(0);
        Assert.False(broken.IsValid);
        SolidBoolean difference = new(SetOperation.Difference);
        Operands<Brep> bricks = new([left, broken, right], Seq(cutter));
        using SolidBooleanShapes cut = await RhinoHost.RunAsync(difference.Attempt(ModelGrid.Model, bricks));
        Assert.Equal([0, 2], cut.Sources.Bind(static owners => owners).Order());
        Assert.All(cut.Values, static piece => Assert.Equal(8d, piece.GetVolume(), piece.GetArea() * ModelGrid.Model.Absolute));
        (Seq<int> at, Error error) = Assert.Single(cut.Refused);
        Assert.Equal(Seq(1), at);
        _ = Expect.FailedReason(Fin.Fail<Unit>(error), RhinoReason.Invalid);
        Assert.Equal(Some(1), (await Expect.FailReasonAsync(difference.Run(ModelGrid.Model, bricks), RhinoReason.Invalid)).Index);

        using Brep beside = new Box(new BoundingBox(13, 0, 0, 24, 2, 2)).ToBrep();
        Assert.NotNull(beside);
        using SolidBooleanShapes spared = await RhinoHost.RunAsync(difference.Attempt(ModelGrid.Model, new Operands<Brep>([left, beside], Seq(cutter, broken))));
        Assert.Equal(8d, Assert.Single(spared.From(0)).GetVolume(), 40d * ModelGrid.Model.Absolute);
        (at, error) = Assert.Single(spared.Refused);
        Assert.Equal(Seq(1), at);
        Assert.Equal(Seq(1), Assert.Single(error.Findings.OfType<Finding.FailedCutters>()).Inputs);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ACutThatOnlyClosesAtALooserToleranceIsRefusedUnlessThatToleranceWasGiven(bool allowed) {
        double looser = 4d * ModelGrid.Model.Absolute;
        using Brep block = new Box(new BoundingBox(0, 0, 0, 8, 6, 4)).ToBrep();
        Assert.NotNull(block);
        double near = looser / 2d;
        using Brep sheet = Brep.CreateFromCornerPoints(new Point3d(3, near, -1), new Point3d(3, 7, -1), new Point3d(3, 7, 5), new Point3d(3, near, 5), ModelGrid.Model.Absolute);
        SolidBoolean difference = new(SetOperation.Difference) { LooserTolerance = Conversions.Present(allowed, looser) };
        using SolidBooleanShapes cut = await RhinoHost.RunAsync(difference.Attempt(ModelGrid.Model, new Operands<Brep>([block], Seq(sheet))));
        Assert.Equal(allowed ? Seq<int>() : Seq(0), cut.Refused.Bind(static row => row.At));
        Assert.Equal(allowed ? Seq((looser, Seq(0))) : Seq<(double, Seq<int>)>(), toSeq(cut.Findings.OfType<Finding.ToleranceRaised>()).Map(static raised => (raised.Tolerance, raised.Inputs)));
    }

    // --- [REVISIONS]

    [Fact]
    public Task MovingOneJointCutsOnlyTheStonesItTouchesAndLeavesTheOthersAsTheyWere()
        => Gen.Int[5, 9].Select(Gen.Int[0, 3], Gen.Int[1, 9]).SampleAsync(static async (count, moved, shift) => {
            const double Length = 10d;
            const double Half = 0.3d;
            using Shapes<Brep> stones = new(toSeq(Range(0, count)).Map(static at =>
                Assert.IsType<Brep>(new Box(new BoundingBox(at * Length, 0, 0, (at + 1) * Length, 5, 4)).ToBrep())).Strict());
            using Shapes<Brep> joints = new(toSeq(Range(1, count - 1)).Add(moved + 1).Map((at, index) => {
                double center = at * Length + (index == count - 1 ? shift / 50d : 0d);
                return Assert.IsType<Brep>(new Box(new BoundingBox(center - Half, -1, -1, center + Half, 6, 5)).ToBrep());
            }).Strict());
            Seq<Brep> standing = joints.Values.Take(count - 1).Strict();
            Seq<Brep> after = standing.Map((joint, at) => at == moved ? joints.Values[count - 1] : joint).Strict();
            using SolidBooleanShapes first = await RhinoHost.RunAsync(
                new SolidBoolean(SetOperation.Difference).Attempt(ModelGrid.Model, new Operands<Brep>(stones.Values, Some(standing))));
            Seq<Brep> before = toSeq(Range(0, count)).Map(at => Assert.Single(first.From(at))).Strict();
            using SolidBooleanShapes second = await RhinoHost.RunAsync(first.Updated(ModelGrid.Model, new Operands<Brep>(stones.Values, Some(after))));
            Assert.Empty(second.Refused);
            Assert.All(before, (piece, at) => {
                Brep now = Assert.Single(second.From(at));
                bool touched = at == moved || at == moved + 1;
                Assert.Equal(!touched, ReferenceEquals(piece, now));
                Assert.Equal(touched, piece.Disposed);
                double ends = Half * ((at > 0 ? 1 : 0) + (at < count - 1 ? 1 : 0)) + (at == moved ? -shift / 50d : at == moved + 1 ? shift / 50d : 0d);
                Assert.Equal(20d * (Length - ends), now.GetVolume(), now.GetArea() * ModelGrid.Model.Absolute);
            });
            _ = await Expect.FailReasonAsync(first.Updated(ModelGrid.Model, new Operands<Brep>(stones.Values, Some(standing))), RhinoReason.Unavailable);
        }, iter: 8);

    [Fact]
    public async Task AnUpdateThatLosesAStoneFailsAndLeavesTheEarlierStonesUntilAPartialAnswerIsAskedFor() {
        using Brep left = new Box(new BoundingBox(0, 0, 0, 4, 2, 2)).ToBrep();
        Assert.NotNull(left);
        using Brep right = new Box(new BoundingBox(20, 0, 0, 24, 2, 2)).ToBrep();
        Assert.NotNull(right);
        using Brep broken = right.DuplicateBrep();
        _ = broken.Faces.Add(0);
        Assert.False(broken.IsValid);
        using Brep joint = new Box(new BoundingBox(-1, -1, 1, 25, 3, 3)).ToBrep();
        Assert.NotNull(joint);
        using SolidBooleanShapes cut = await RhinoHost.RunAsync(new SolidBoolean(SetOperation.Difference).Run(ModelGrid.Model, new Operands<Brep>([left, right], Seq(joint))));
        Brep standing = Assert.Single(cut.From(0));
        Operands<Brep> changed = new([left, broken], Seq(joint));
        Assert.Equal(Some(1), (await Expect.FailReasonAsync(cut.Updated(ModelGrid.Model, changed), RhinoReason.Invalid)).Index);
        Assert.All(cut.Values, static piece => Assert.False(piece.Disposed));
        using SolidBooleanShapes rest = await RhinoHost.RunAsync(cut.AttemptUpdated(ModelGrid.Model, changed));
        Assert.Same(standing, Assert.Single(rest.Values));
        Assert.Equal(Seq(1), Assert.Single(rest.Refused).At);
    }

    [Fact]
    public Task APlanarSplitCountsOverlappingCuttersOnlyOnce()
        => Gen.Int[1, 5].Select(Gen.Int[1, 5], Gen.Int[2, 8]).SampleAsync(static async (side, overlap, height) => {
            int width = 4 * side + overlap;
            using PlaneSurface face = new(Plane.WorldYZ, new Interval(0, width), new Interval(0, height));
            using PlaneSurface left = new(Plane.WorldYZ, new Interval(side, 2 * side + overlap), new Interval(-1, height + 1));
            using PlaneSurface right = new(Plane.WorldYZ, new Interval(2 * side, width - side), new Interval(-1, height + 1));
            using Brep source = face.ToBrep();
            Assert.NotNull(source);
            using Brep one = left.ToBrep();
            Assert.NotNull(one);
            using Brep two = right.ToBrep();
            Assert.NotNull(two);
            using Shapes<Brep> split = await RhinoHost.RunAsync(new SolidBoolean(SetOperation.Split) { Planar = Plane.WorldYZ }
                .Run(ModelGrid.Model, new Operands<Brep>([source], Seq(one, two))));
            Assert.Equal(Seq(Seq(0), Seq(0), Seq(0)), split.Sources);
            Assert.Equal(3, split.Values.Count);
            Assert.All(split.Values.Take(2).OrderBy(static part => part.GetBoundingBox(accurate: true).Min.Y), (part, index) => {
                using AreaMassProperties? region = AreaMassProperties.Compute(part);
                Assert.NotNull(region);
                Assert.Equal((double)side * height, region.Area, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(0, index is 0 ? side / 2d : width - side / 2d, height / 2d), region.Centroid, ModelGrid.Model.Absolute);
            });
            Assert.Equal((width - 2d * side) * height, split.Values[2].GetArea(), ModelGrid.Model.Absolute);
        }, iter: 12);
}
