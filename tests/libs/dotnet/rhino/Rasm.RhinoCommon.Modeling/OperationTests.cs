using System.Collections.Concurrent;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class OperationTests : IProgress<double> {
    private readonly ConcurrentQueue<double> _reports = new();

    private Conditions Reporting => new(ModelGrid.Model) { Progress = Some<IProgress<double>>(this) };

    void IProgress<double>.Report(double value) => _reports.Enqueue(value);

    [Fact]
    public async Task RefusedChamfersKeepTheirPlacesInBatchResultsAndProgress() {
        using PolylineCurve touching = new([Point3d.Origin, new(4, 0, 0), new(4, 2, 0), new(8, 2, 0)]);
        using PolylineCurve first = new([Point3d.Origin, new(4, 0, 0), new(4, 3, 0), new(8, 3, 0)]);
        using PolylineCurve last = new([Point3d.Origin, new(4, 0, 0), new(4, 7, 0), new(8, 7, 0)]);
        using Batch<Shapes<Curve>> batch = await RhinoHost.RunAsync(
            new CurveEdit.ChamferCorners(1d, 1d).Each(Reporting, [touching, first, touching, last]));
        Assert.Equal(Seq(Seq(0), Seq(2)), batch.Refused.Map(static row => row.At));
        Assert.All(batch.Refused, static row => Assert.Equal(Some(RhinoReason.OutOfRange), row.Error.Single<Fault<RhinoReason>>().Reason));
        Assert.Equal(Seq(1, 3), batch.Made.Map(static row => row.Source));
        Assert.All(batch.Made, static row => Assert.Equal(
            4d + (row.Source is 1 ? 3d : 7d) + 2d * double.Sqrt(2d), Assert.Single(row.Made.Values).GetLength(), ModelGrid.Model.Absolute));
        Assert.Equal(Seq(0.25d, 0.5d, 0.75d, 1d), toSeq(_reports));
    }

    [Fact]
    public async Task CancellationDuringTheSecondDeformationAbortsTheBatchWithoutChangingEitherInput() {
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        using LineCurve first = new(Point3d.Origin, new Point3d(2, 0, 0));
        using LineCurve second = new(new Point3d(7, 0, 0), new Point3d(9, 0, 0));
        Morph.Function move = new(point => {
            Conversions.Present(point.X is >= 7d, stop).Iter(static source => source.Cancel());
            return point + Vector3d.ZAxis;
        });
        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => new Deformed<Curve>(move).Each(Reporting, [first, second]).RunAsync(stop.Token).AsTask());
        Assert.Equal(0.5d, Assert.Single(_reports));
        Assert.Equal(Point3d.Origin, first.PointAtStart);
        Assert.Equal(new Point3d(9, 0, 0), second.PointAtEnd);
    }

    [Fact]
    public async Task CancellingLeavesAHostCallThatCannotStopToFinishOnItsOwnCopy() {
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        TaskCompletionSource<Mesh> started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource finish = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Task<Mesh> running = Operations.Abandonable(Seq(sheet), held => IO.liftAsync(async () => {
            started.SetResult(held[0]);
            await finish.Task;
            return held[0].DuplicateMesh();
        })).RunAsync(stop.Token).AsTask();
        Mesh copy = await started.Task;
        await stop.CancelAsync();
        Exception failure = await Assert.ThrowsAnyAsync<Exception>(() => running);
        Assert.True(Error.New(failure).Is(Errors.Cancelled));
        Assert.NotSame(sheet, copy);
        Assert.False(copy.Disposed);
        finish.SetResult();
    }
}
