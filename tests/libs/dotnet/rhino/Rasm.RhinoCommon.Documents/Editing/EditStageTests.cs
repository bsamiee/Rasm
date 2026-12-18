using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Editing;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EditStageTests {

    // --- [STEP_ORDER]

    [Fact]
    public Task ADeclinedStepPreservesItsPrefixAndStopsBeforeTheNextMutation()
        => Gen.Int[0, 12].Select(Gen.Int[1, 8]).SampleAsync(static async (prefix, suffix) => {
            using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
            Seq<Step<LineCurve>> steps = toSeq(Enumerable.Range(0, prefix + 1 + suffix)).Map(at => Step.Of<LineCurve>(curve =>
                at != prefix && curve.Transform(Transform.Translation(curve.PointAtEnd.X, at, 0))));
            Fault<RhinoReason> failure = (await EditStage.InPlace<LineCurve>().Apply(line, steps).RequireFailureAsync()).Single<Fault<RhinoReason>>();
            Assert.Equal(Some(RhinoReason.Declined), failure.Reason);
            Assert.Equal(Some(prefix), failure.Index);
            Assert.Equal(new Point3d(1 << prefix, prefix * (prefix - 1) / 2, 0), line.PointAtEnd);
        });

    [Fact]
    public async Task AResetIsAppliedAfterAnEarlierEditInvalidatesIt() {
        using Point live = new(Point3d.Origin);
        Step<Point> reset = Step.Set<Point, double>(static point => point.Location.X, static (point, value) => point.Location = point.Location with { X = value }, 0d);
        using Point result = await RhinoHost.RunAsync(EditStage.Geometry<Point>().Apply(live, [
            reset,
            Step.Transformed<Point>(Transform.Translation(3, 5, 7)),
            reset,
        ]));
        Assert.Equal(new Point3d(0, 5, 7), result.Location);
        Assert.Equal(Point3d.Origin, live.Location);
    }

    // --- [FAILED_REPLACEMENTS]

    public static TheoryData<Error, RhinoReason> StepFailures
        => new() {
            { Fault.Of(RhinoReason.OutOfRange, typeof(LineCurve)), RhinoReason.OutOfRange },
            { Error.New(nameof(StepFailures)), RhinoReason.Declined },
        };

    [Theory]
    [MemberData(nameof(StepFailures), DisableDiscoveryEnumeration = true)]
    public async Task AFailedReplacementDisposesEveryStagedCurveAndReportsTheOriginalStepIndex(Error inner, RhinoReason reason) {
        using LineCurve live = new(Point3d.Origin, new Point3d(1, 0, 0));
        using LineCurve replacement = new(Point3d.Origin, new Point3d(2, 0, 0));
        Atom<Option<LineCurve>> staged = Atom(Option<LineCurve>.None);
        Error failure = await EditStage.Geometry<LineCurve>().Apply(live, [
            Step.Then<LineCurve>(curve => staged.SwapIO(_ => Some(curve)).Map(_ => replacement)),
            Step.Then<LineCurve>(_ => IO.fail<LineCurve>(inner)),
        ]).RequireFailureAsync();

        Fault<RhinoReason> fault = failure.Single<Fault<RhinoReason>>();
        Assert.Equal((Some(reason), Some(1)), (fault.Reason, fault.Index));
        Assert.True(inner.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> original ? Equals(original.Subject, fault.Subject) : fault.Inner == Some(inner));
        Assert.True(Assert.Single(staged.Value.ToSeq()).Disposed);
        Assert.True(replacement.Disposed);
        Assert.False(live.Disposed);
    }

    [Fact]
    public async Task GeometryStageFailsAsInvalidOnAnInvalidResultAndLeavesTheLiveGeometry() {
        using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
        Fault<RhinoReason> fault = (await EditStage.Geometry<LineCurve>().Apply(line, [Step.Of<LineCurve>(static copy => copy.SetEndPoint(copy.PointAtStart))])
            .RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((RhinoReason.Invalid, true), (fault.Reason, fault.Inner.IsSome));
        Assert.Equal((true, 1.0), (line.IsValid, line.GetLength()));
    }
}
