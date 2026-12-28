using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.DocObjects;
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
        Step<Point> reset = Step.Set(static (Point point) => point.Location.X, 0d);
        using Point result = await RhinoHost.RunAsync(EditStage.Geometry<Point>().Apply(live, [
            reset,
            Step.Transformed<Point>(Transform.Translation(3, 5, 7)),
            reset,
        ]));
        Assert.Equal(new Point3d(0, 5, 7), result.Location);
        Assert.Equal(Point3d.Origin, live.Location);
    }

    [Fact]
    public async Task AValueTheHostIgnoresFailsAndOneItTakesIsKnownAsHeld() {
        using DimensionStyle style = new() { TextHeight = 3d };
        Fault<RhinoReason> ignored = (await EditStage.InPlace<DimensionStyle>().Apply(style, [Step.Set(static (DimensionStyle row) => row.TextHeight, -1d)])
            .RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Declined), 3d), (ignored.Reason, style.TextHeight));

        Step<DimensionStyle> taken = Step.Set(static (DimensionStyle row) => row.TextHeight, 5d);
        Assert.False(EditStage.Held(style, [taken]));
        DimensionStyle written = await RhinoHost.RunAsync(EditStage.InPlace<DimensionStyle>().Apply(style, [taken]));
        Assert.Equal((5d, true), (written.TextHeight, EditStage.Held(written, [taken])));
    }

    // --- [FAILED_REPLACEMENTS]

    [Fact]
    public async Task AThrownStepDisposesEveryStagedCurveAndKeepsTheHostException() {
        InvalidOperationException cause = new();
        using LineCurve live = new(Point3d.Origin, new Point3d(1, 0, 0));
        using LineCurve replacement = new(Point3d.Origin, new Point3d(2, 0, 0));
        Atom<Option<LineCurve>> staged = Atom(Option<LineCurve>.None);
        Error failure = await EditStage.Geometry<LineCurve>().Apply(live, [
            Step.Then<LineCurve>(curve => staged.SwapIO(_ => Some(curve)).Map(_ => replacement)),
            Step.Of<LineCurve>(_ => throw cause),
        ]).RequireFailureAsync();

        Assert.Same(cause, failure.ToException());
        Assert.True(Assert.Single(staged.Value.ToSeq()).Disposed);
        Assert.True(replacement.Disposed);
        Assert.False(live.Disposed);
    }

    [Fact]
    public async Task AComponentFailureKeepsItsPositionWithinTheStep() {
        using Mesh mesh = new();
        mesh.Vertices.Add(Point3d.Origin);
        Error failure = await EditStage.InPlace<Mesh>().Apply(mesh, [
            Step.At<Mesh>(ComponentIndexType.MeshVertex, [0, 0, 1], static (_, _) => true),
        ]).RequireFailureAsync();
        Fault<RhinoReason> fault = failure.Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(2)), (fault.Reason, fault.Index));
    }

    public static TheoryData<Error, Error> StepFailures {
        get {
            Error foreign = Error.New(nameof(Mesh));
            Fault<RhinoReason> unreadable = Fault.Of(RhinoReason.Unreadable, typeof(Point));
            return new() {
                { foreign, foreign },
                { Error.Many(foreign, unreadable), Error.Many(foreign, unreadable with { Index = 0 }) },
            };
        }
    }

    [Theory]
    [MemberData(nameof(StepFailures), DisableDiscoveryEnumeration = true)]
    public async Task AStepIndexesOnlyRhinoFaultsAndPreservesForeignErrorsInOrder(Error errors, Error expected) {
        using Point point = new(Point3d.Origin);
        Error failure = await EditStage.InPlace<Point>().Apply(point, [Step.Then<Point>(_ => IO.fail<Point>(errors))]).RequireFailureAsync();
        Assert.Equal(expected, failure);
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
