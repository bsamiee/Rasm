using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class OperationTests {
    [Fact]
    public async Task ARejectedDomainRollsBackAnEarlierReversalAndIdentifiesTheFailingStep() {
        using PolyCurve path = new();
        Assert.True(path.Append(new Line(Point3d.Origin, new Point3d(4, 0, 0))));
        Assert.True(path.Append(new Line(new Point3d(4, 0, 0), new Point3d(4, 6, 0))));
        Interval original = path.Domain;
        Recipe<Curve> edit = new(new CurveEdit.Reverse(), new CurveEdit.Reparameterize(new Interval(5, 1)));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(edit.Run(ModelGrid.Model, path), RhinoReason.Declined);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(original, path.Domain);
        Assert.Equal(Point3d.Origin, path.PointAtStart);
        Assert.Equal(new Point3d(4, 6, 0), path.PointAtEnd);
        Assert.Equal(new Point3d(4, 0, 0), path.PointAt(path.SegmentDomain(1).T0));
    }

    [Fact]
    public Task CurveEditsComposeInOrderAndLeaveTheBorrowedCurveAliveEvenWhenTheyCancelOut()
        => Gen.Int[0, 2].Array[0, 9].Select(ModelGrid.Point, ModelGrid.Size).SampleAsync(static async (steps, origin, width) => {
            using LineCurve source = new(origin, origin + width * Vector3d.XAxis);
            Transform turn = Transform.Rotation(double.Pi / 2d, Vector3d.ZAxis, Point3d.Origin);
            Transform slide = Transform.Translation(7, -2, 3);
            GeometryEdit<Curve>[] edits = [new CurveEdit.Reverse(), new Transformed<Curve>(turn), new Transformed<Curve>(slide)];
            Recipe<Curve> recipe = new(toSeq(steps.Select(index => edits[index])));
            Line expected = steps.Aggregate(new Line(source.PointAtStart, source.PointAtEnd), (line, index) => index switch {
                0 => new Line(line.To, line.From),
                1 => new Line(turn * line.From, turn * line.To),
                _ => new Line(slide * line.From, slide * line.To),
            });
            using (Curve result = await RhinoHost.RunAsync(recipe.Run(ModelGrid.Model, source).Bind(static made => made.Only))) {
                Assert.InRange(result.PointAtStart.DistanceTo(expected.From), 0d, ModelGrid.Model.Absolute);
                Assert.InRange(result.PointAtEnd.DistanceTo(expected.To), 0d, ModelGrid.Model.Absolute);
            }
            Assert.Equal(origin, source.PointAtStart);
            Assert.Equal(origin + width * Vector3d.XAxis, source.PointAtEnd);
        });

    [Fact]
    public Task ARefusedChamferKeepsItsInputIndexAndDoesNotDisplaceLaterResults()
        => Gen.Int[3, 9].Select(Gen.Int[10, 20]).SampleAsync(static async (first, last) => {
            using PolylineCurve shortPath = new([Point3d.Origin, new(4, 0, 0), new(4, 1, 0), new(8, 1, 0)]);
            using PolylineCurve longPath = new([Point3d.Origin, new(4, 0, 0), new(4, first, 0), new(8, first, 0)]);
            using PolylineCurve longer = new([Point3d.Origin, new(4, 0, 0), new(4, last, 0), new(8, last, 0)]);
            using Batch<Shapes<Curve>> batch = await RhinoHost.RunAsync(
                new CurveEdit.ChamferCorners(1d, 1d).Each(ModelGrid.Model, [shortPath, longPath, shortPath, longer]));
            Assert.Equal(new[] { 0, 2 }, batch.Refused.Map(static row => row.Source));
            Assert.All(batch.Refused, static row => Assert.Equal(RhinoReason.OutOfRange, row.Error.Single<Fault<RhinoReason>>().Reason));
            Assert.Equal(new[] { 1, 3 }, batch.Made.Map(static row => row.Source));
            Assert.All(batch.Made, row => Assert.Equal(
                4d + (row.Source == 1 ? first : last) + 2d * double.Sqrt(2d), Assert.Single(row.Made.Values).GetLength(), ModelGrid.Model.Absolute));
        }, iter: 12);

    [Fact]
    public async Task CancellationDuringTheSecondDeformationAbortsTheBatchWithoutChangingEitherInput() {
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        using EnvIO environment = EnvIO.New(token: stop.Token);
        using LineCurve first = new(Point3d.Origin, new Point3d(2, 0, 0));
        using LineCurve second = new(new Point3d(7, 0, 0), new Point3d(9, 0, 0));
        Morph.Function move = new(point => {
            Optional(point.X >= 7d ? stop : null).Iter(static source => source.Cancel());
            return point + Vector3d.ZAxis;
        });
        Fin<Batch<Shapes<Curve>>> result = await new Deformed<Curve>(move).Each(ModelGrid.Model, [first, second]).RunSafeAsync(environment);
        Assert.True(stop.IsCancellationRequested);
        Assert.True(result.RequireFailure().IsCancellation);
        Assert.Equal(Point3d.Origin, first.PointAtStart);
        Assert.Equal(new Point3d(9, 0, 0), second.PointAtEnd);
    }

    [Fact]
    public async Task RequiringOneCurveReleasesEveryDisconnectedPieceAndReportsTheActualCount() {
        using LineCurve first = new(Point3d.Origin, new Point3d(3, 4, 0));
        using LineCurve second = new(new Point3d(20, 1, 0), new Point3d(23, 5, 0));
        Shapes<Curve> joined = await RhinoHost.RunAsync(new CurveCombination.Joined().Run(ModelGrid.Model, [first, second]));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(joined.Only, RhinoReason.Mismatched);
        Assert.Equal(2, Assert.IsType<int>(fault.Subject));
        Assert.All(joined.Values, static piece => Assert.True(piece.Disposed));
        Assert.Equal(10d, first.GetLength() + second.GetLength(), ModelGrid.Model.Absolute);
    }
}
