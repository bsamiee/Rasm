using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SurfaceEditTests {

    // --- [KNOTS]

    [Fact]
    public Task TheClosestInteriorKnotInParameterSpaceDisappearsOnlyFromTheRequestedAxis()
        => Gen.Bool.Select(Gen.Int[35, 45]).SampleAsync(static async (alongU, step) => {
            double[] xs = [0d, 5d, 2d, 1d];
            double[] ys = [0d, 5d, 2d, 1d];
            using NurbsSurface surface = NurbsSurface.Create(
                dimension: 3, isRational: false, order0: 2, order1: 2, xs.Length, ys.Length);
            Assert.NotNull(surface);
            Assert.True(surface.KnotsU.CreateUniformKnots(1d));
            Assert.True(surface.KnotsV.CreateUniformKnots(2d));
            Assert.True(surface.SetDomain(1, new Interval(20d, 26d)));
            Assert.All(
                from u in Enumerable.Range(0, xs.Length)
                from v in Enumerable.Range(0, ys.Length)
                select (u, v),
                at => Assert.True(surface.Points.SetPoint(at.u, at.v, new Point3d(xs[at.u], ys[at.v], 0d))));
            SurfaceDirection direction = alongU ? SurfaceDirection.U : SurfaceDirection.V;
            double fraction = step / 100d;
            double parameter = alongU ? fraction : 20d + 2d * fraction;

            using Surface result = await RhinoHost.RunAsync(
                new SurfaceEdit.Knots(direction, new KnotChange.RemoveNearest(parameter)).Run(ModelGrid.Model, surface).Bind(static made => made.Only));

            NurbsSurface edited = Assert.IsType<NurbsSurface>(result);
            Assert.Equal(alongU ? [0d, 2d, 3d] : [0d, 1d, 2d, 3d], edited.KnotsU);
            Assert.Equal(alongU ? [20d, 22d, 24d, 26d] : [20d, 24d, 26d], edited.KnotsV);
            Assert.Equal([0d, 1d, 2d, 3d], surface.KnotsU);
            Assert.Equal([20d, 22d, 24d, 26d], surface.KnotsV);
        }, iter: 16);

    [Fact]
    public async Task AParameterOutsideTheKnotDomainCannotRemoveItsNearestInteriorKnot() {
        using NurbsSurface surface = NurbsSurface.CreateFromPlane(
            Plane.WorldXY, new Interval(-2d, 3d), new Interval(4d, 8d), 2, 2, 5, 5);
        Assert.NotNull(surface);
        double outside = surface.Domain(0).T1 + 1d;

        _ = await Expect.FailReasonAsync(
            new SurfaceEdit.Knots(SurfaceDirection.U, new KnotChange.RemoveNearest(outside)).Run(ModelGrid.Model, surface),
            RhinoReason.OutOfRange);
    }

    // --- [MATCHING]

    [Fact]
    public async Task MatchingToADocumentCurveDispatchesFromAWorkerToRhinosMainThread() {
        bool dispatched = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from surface in use(() => Assert.IsType<NurbsSurface>(NurbsSurface.CreateFromPlane(
                 Plane.WorldXY, new Interval(0d, 8d), new Interval(0d, 3d), 2, 2, 4, 4)))
             from line in use(static () => new LineCurve(new Point3d(0, 0, 0.5), new Point3d(8, 0, 0.5)))
             from target in IO.lift(() => Assert.IsType<Curve>(doc.Objects.FindId(doc.Objects.AddCurve(line))?.Geometry, exactMatch: false))
             from controlled in IO.lift(() => Assert.True(target.IsDocumentControlled))
             from main in IO.lift(static () => Environment.CurrentManagedThreadId)
             from matched in IO.liftVAsync(environment => new ValueTask<bool>(Task.Run(async () => {
                 TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
                 AsyncLocal<bool> matching = new(change => _ = change.ThreadContextChanged && change.CurrentValue && Environment.CurrentManagedThreadId == main
                     && entered.TrySetResult()) {
                     Value = true,
                 };
                 using Shapes<Surface> result = await new SurfaceEdit.MatchSide(IsoStatus.South, target)
                     .Run(ModelGrid.Model, surface).RunAsync(environment.Token).ConfigureAwait(false);
                 return entered.Task.IsCompleted;
             }, environment.Token)))
             select matched).Bracket()));

        Assert.True(dispatched);
    }

    // --- [PARAMETERIZATION]

    [Fact]
    public Task ChangingTheVDomainPreservesThePhysicalSurfaceAndItsUDomain()
        => ModelGrid.Fraction.Select(ModelGrid.Fraction).SampleAsync(static async (u, v) => {
            Plane frame = new(new Point3d(2, 3, 5), Vector3d.ZAxis, Vector3d.XAxis);
            using PlaneSurface patch = new(frame, new Interval(-3, 7), new Interval(2, 6));

            using Surface result = await RhinoHost.RunAsync(new SurfaceEdit.Reparameterize(SurfaceDirection.V, new Interval(-1, 1))
                .Run(ModelGrid.Model, patch).Bind(static made => made.Only));

            Point3d expected = frame.PointAt(10d * u - 3d, 4d * v + 2d);
            RhinoHost.PointsClose(expected, result.PointAt(10d * u - 3d, 2d * v - 1d), ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(expected, patch.PointAt(10d * u - 3d, 4d * v + 2d), ModelGrid.Model.Absolute);
        }, iter: 16);

    // --- [DIVISION]

    [Fact]
    public async Task TakingTheLowerPieceReleasesTheUpperPieceWithoutClosingTheOriginalSurface() {
        using PlaneSurface sheet = new(Plane.WorldYZ, new Interval(-4, 8), new Interval(1, 6));
        DividedSurface split = await RhinoHost.RunAsync(new SurfaceDivision.At(SurfaceDirection.U, -1d).Run(ModelGrid.Model, sheet));
        Surface upper = Assert.Single(split.Upper);

        using Surface lower = await RhinoHost.RunAsync(split.Only);

        Assert.True(upper.Disposed);
        Assert.False(sheet.Disposed);
        using AreaMassProperties area = AreaMassProperties.Compute(lower) ?? throw NotNullException.ForNullValue();
        Assert.NotNull(area);
        Assert.Equal(15d, area.Area, ModelGrid.Model.Absolute);
    }
}
