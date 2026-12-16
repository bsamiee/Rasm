using System.Collections.Concurrent;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class OperationTests : IProgress<double> {
    private readonly ConcurrentQueue<double> _reports = new();

    void IProgress<double>.Report(double value) => _reports.Enqueue(value);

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
            Point3d Expected(Point3d point) => steps.Aggregate(point, static (at, step) => step switch {
                1 => new Point3d(-at.Y, at.X, at.Z),
                2 => new Point3d(at.X + 7d, at.Y - 2d, at.Z + 3d),
                _ => at,
            });
            bool reversed = steps.Count(static step => step == 0) % 2 == 1;
            Point3d end = origin + width * Vector3d.XAxis;
            using (Curve result = await RhinoHost.RunAsync(recipe.Run(ModelGrid.Model, source).Bind(static made => made.Only))) {
                RhinoHost.PointsClose(Expected(reversed ? end : origin), result.PointAtStart, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(Expected(reversed ? origin : end), result.PointAtEnd, ModelGrid.Model.Absolute);
            }
            Assert.Equal(origin, source.PointAtStart);
            Assert.Equal(end, source.PointAtEnd);
        });

    [Fact]
    public async Task RefusedChamfersKeepTheirPlacesInBatchResultsAndProgress() {
        using PolylineCurve touching = new([Point3d.Origin, new(4, 0, 0), new(4, 2, 0), new(8, 2, 0)]);
        using PolylineCurve first = new([Point3d.Origin, new(4, 0, 0), new(4, 3, 0), new(8, 3, 0)]);
        using PolylineCurve last = new([Point3d.Origin, new(4, 0, 0), new(4, 7, 0), new(8, 7, 0)]);
        Conditions conditions = new(ModelGrid.Model) { Progress = Some<IProgress<double>>(this) };
        using Batch<Shapes<Curve>> batch = await RhinoHost.RunAsync(
            new CurveEdit.ChamferCorners(1d, 1d).Each(conditions, [touching, first, touching, last]));
        Assert.Equal(Seq(0, 2), batch.Refused.Map(static row => row.Source));
        Assert.All(batch.Refused, static row => Assert.Equal(RhinoReason.OutOfRange, row.Error.Single<Fault<RhinoReason>>().Reason));
        Assert.Equal(Seq(1, 3), batch.Made.Map(static row => row.Source));
        Assert.All(batch.Made, row => Assert.Equal(
            4d + (row.Source == 1 ? 3d : 7d) + 2d * double.Sqrt(2d), Assert.Single(row.Made.Values).GetLength(), ModelGrid.Model.Absolute));
        Assert.Equal(Seq(0.25d, 0.5d, 0.75d, 1d), toSeq(_reports));
    }

    [Fact]
    public async Task AnInPlaceMorphCannotOverwriteANewerObjectThatKeptTheSameId() {
        Line revision = new(new Point3d(2, 3, 0), new Point3d(2, 11, 0));
        (Guid original, Fin<Guid> result, Point3d start, Point3d end) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddLine(new Line(Point3d.Origin, new Point3d(6, 0, 0))))
            let replacement = new Lazy<bool>(() => doc.Objects.Replace(id, revision))
            let move = new Morph.Function(point => replacement.Value ? point + Vector3d.ZAxis : Point3d.Unset)
            from write in DeformedObjects.Apply(doc, ModelGrid.Model, id, move, ObjectMorphMode.Rigid, MorphPlacement.InPlace).Try().Run().As()
            let surviving = Assert.IsAssignableFrom<Curve>(doc.Objects.FindId(id).Geometry)
            select (id, write, surviving.PointAtStart, surviving.PointAtEnd)));
        Assert.Equal(original, Assert.IsType<Guid>(Expect.FailedReason(result, RhinoReason.Mismatched).Subject));
        Assert.Equal((revision.From, revision.To), (start, end));
    }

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
        Conditions conditions = new(ModelGrid.Model) { Progress = Some<IProgress<double>>(this) };
        Fin<Batch<Shapes<Curve>>> result = await new Deformed<Curve>(move).Each(conditions, [first, second]).RunSafeAsync(environment);
        Assert.True(stop.IsCancellationRequested);
        Assert.True(result.RequireFailure().IsCancellation);
        Assert.Equal(0.5d, Assert.Single(_reports));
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
        Assert.Collection(joined.Values, static piece => Assert.True(piece.Disposed), static piece => Assert.True(piece.Disposed));
        Assert.Equal(10d, first.GetLength() + second.GetLength(), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ACallbackExceptionRefusesOnlyItsOwnBatchRowAndRetainsTheOriginalError() {
        using LineCurve good = new(Point3d.Origin, new Point3d(3, 4, 0));
        using LineCurve bad = new(new Point3d(-8, 1, 0), new Point3d(-2, 0, 0));
        Deformed<Curve> move = new(new Morph.Function(static point => point.X < 0d ? throw new FormatException() : point + Vector3d.ZAxis));
        using Batch<Shapes<Curve>> batch = await RhinoHost.RunAsync(move.Each(ModelGrid.Model, [bad, good]));
        (int source, Error error) = Assert.Single(batch.Refused);
        Assert.Equal(0, source);
        Assert.True(error.Single<Fault<RhinoReason>>().Inner.Exists(static inner => inner.HasException<FormatException>()));
        (int index, Shapes<Curve> shapes) = Assert.Single(batch.Made);
        Assert.Equal(1, index);
        RhinoHost.PointsClose(new Point3d(3, 4, 1), Assert.Single(shapes.Values).PointAtEnd, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task AnEmptyRecipeOwnsItsResultEvenWhenNothingHadToChange() {
        using LineCurve source = new(Point3d.Origin, new Point3d(3, 4, 0));
        using (Shapes<Curve> copy = await RhinoHost.RunAsync(new Recipe<Curve>().Run(ModelGrid.Model, source))) {
            Assert.True(Assert.Single(copy.Values).Reverse());
            Assert.Equal(Point3d.Origin, source.PointAtStart);
        }
        Assert.Equal(5d, source.GetLength(), ModelGrid.Model.Absolute);
    }
}
