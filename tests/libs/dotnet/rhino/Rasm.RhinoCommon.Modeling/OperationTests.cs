using System.Collections.Concurrent;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.Telemetry;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OperationTests : IProgress<double> {

    // --- [PROGRESS]

    private readonly ConcurrentQueue<double> _reports = new();

    void IProgress<double>.Report(double value) => _reports.Enqueue(value);

    [Fact]
    public async Task RefusedChamfersKeepTheirPlacesInBatchResultsAndProgress() {
        using PolylineCurve touching = new([Point3d.Origin, new(4, 0, 0), new(4, 2, 0), new(8, 2, 0)]);
        using PolylineCurve first = new([Point3d.Origin, new(4, 0, 0), new(4, 3, 0), new(8, 3, 0)]);
        using PolylineCurve last = new([Point3d.Origin, new(4, 0, 0), new(4, 7, 0), new(8, 7, 0)]);
        Conditions conditions = new(ModelGrid.Model) { Progress = Some<IProgress<double>>(this) };
        using Batch<Shapes<Curve>> batch = await RhinoHost.RunAsync(
            new CurveEdit.ChamferCorners(1d, 1d).Each(conditions, [touching, first, touching, last]));
        Assert.Equal(Seq(0, 2), batch.Refused.Map(static row => row.Source));
        Assert.All(batch.Refused, static row => Assert.Equal(Some(RhinoReason.OutOfRange), row.Error.Single<Fault<RhinoReason>>().Reason));
        Assert.Equal(Seq(1, 3), batch.Made.Map(static row => row.Source));
        Assert.All(batch.Made, static row => Assert.Equal(
            4d + (row.Source is 1 ? 3d : 7d) + 2d * double.Sqrt(2d), Assert.Single(row.Made.Values).GetLength(), ModelGrid.Model.Absolute));
        Assert.Equal(Seq(0.25d, 0.5d, 0.75d, 1d), toSeq(_reports));
    }

    // --- [INTERRUPTION]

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
}
