using Rasm.RhinoCommon.Documents.Editing;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Editing;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StepTests {
    private static Seq<(Option<RhinoReason> Reason, Option<int> Index)> Refused<T>(Fin<T> within)
        => within.RequireFailure().Failures<Fault<RhinoReason>>().Map(static fault => (fault.Reason, fault.Index)).Strict();

    [Fact]
    public void MixedComponentRequestsReportEveryBadPositionAgainstItsOwnTable() {
        using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 1, 1, 1), 2, 1, 1);
        Assert.NotNull(mesh);

        Assert.Equal([
            (Some(RhinoReason.OutOfRange), Some(1)), (Some(RhinoReason.Mismatched), Some(3)), (Some(RhinoReason.OutOfRange), Some(4)), (Some(RhinoReason.OutOfRange), Some(5)),
        ], Refused(mesh.Within([
            new(ComponentIndexType.MeshFace, 9), new(ComponentIndexType.MeshFace, 10), new(ComponentIndexType.MeshTopologyEdge, 19),
            new(ComponentIndexType.BrepFace, 0), new(ComponentIndexType.MeshTopologyVertex, -1), new(ComponentIndexType.MeshTopologyEdge, 20),
        ])));
    }

    [Theory]
    [InlineData(true, false, 1)]
    [InlineData(false, true, 0)]
    public void CapZeroIsTheBottomAndCapOneIsTheTop(bool bottom, bool top, int open) {
        using Extrusion? created = Extrusion.CreateCylinderExtrusion(new Cylinder(new Circle(Plane.WorldXY, 2), 5), bottom, top);
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(open)), Assert.Single(Refused(Assert.IsType<Extrusion>(created).Within(ComponentIndexType.ExtrusionCapSurface, [0, 1]))));
    }

    [Fact]
    public void EveryPartOfASubdivisionIsKnownByItsIdWhichIsNeverZero() {
        using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 1, 1, 1), 2, 1, 1);
        Assert.NotNull(mesh);
        using SubD? created = SubD.CreateFromMesh(mesh);
        SubD subd = Assert.IsType<SubD>(created);

        Assert.All(Seq(
            (Kind: ComponentIndexType.SubdVertex, Ids: subd.Vertices.Select(static vertex => vertex.Id)),
            (Kind: ComponentIndexType.SubdEdge, Ids: subd.Edges.Select(static edge => edge.Id)),
            (Kind: ComponentIndexType.SubdFace, Ids: subd.Faces.Select(static face => face.Id))), row => {
                Seq<int> ids = toSeq(row.Ids).Map(static id => checked((int)id)).Strict();
                Assert.Equal([(Some(RhinoReason.OutOfRange), Some(ids.Count)), (Some(RhinoReason.OutOfRange), Some(ids.Count + 1))],
                    Refused(subd.Within(row.Kind, ids.Add(0).Add(int.MaxValue))));
            });
    }
}

public sealed class EditStageTests {

    // --- [STEP_ORDER]

    [Fact]
    public async Task ADeclinedStepIsNamedByItsPositionAndNoLaterOneRuns() {
        using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
        Step<LineCurve> doubled = Step.Of<LineCurve>(static curve => curve.Scale(2d));

        Fault<RhinoReason> failure = (await EditStage.InPlace<LineCurve>().Apply(line, [doubled, doubled, Step.Of<LineCurve>(static _ => false), doubled])
            .RequireFailureAsync()).Single<Fault<RhinoReason>>();

        Assert.Equal((Some(RhinoReason.Declined), Some(2)), (failure.Reason, failure.Index));
        Assert.Equal(new Point3d(4, 0, 0), line.PointAtEnd);
    }

    [Fact]
    public async Task AResetIsAppliedAfterAnEarlierEditInvalidatesIt() {
        using Point live = new(Point3d.Origin);
        Step<Point> reset = Step.Set(static (Point point) => point.Location.X, 0d);
        using Point result = await RhinoHost.RunAsync(EditStage.Geometry<Point>().Apply(live, [reset, Step.Transformed<Point>(Transform.Translation(3, 5, 7)), reset]));
        Assert.Equal((new Point3d(0, 5, 7), Point3d.Origin), (result.Location, live.Location));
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
        Assert.Equal((true, true, false), (Assert.Single(staged.Value.ToSeq()).Disposed, replacement.Disposed, live.Disposed));
    }

    [Fact]
    public async Task AStepAddsItsPositionToRhinoFaultsWithoutOneAndLeavesEveryOtherErrorAsItWas() {
        using Point point = new(Point3d.Origin);
        Error foreign = Error.New(nameof(Mesh));
        Fault<RhinoReason> unreadable = Fault.Of(RhinoReason.Unreadable, typeof(Point));
        Fault<RhinoReason> placed = Fault.Of(RhinoReason.OutOfRange, typeof(Point), 7);

        Error failure = await EditStage.InPlace<Point>().Apply(point, [
            Step.Of<Point>(static _ => true), Step.Then<Point>(_ => IO.fail<Point>(Error.Many(foreign, unreadable, placed))),
        ]).RequireFailureAsync();

        Assert.Equal(Error.Many(foreign, unreadable with { Index = 1 }, placed), failure);
    }

    [Fact]
    public async Task AnInvalidResultIsRefusedWithRhinosLogAndLeavesTheLiveGeometry() {
        using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
        Fault<RhinoReason> fault = (await EditStage.Geometry<LineCurve>().Apply(line, [Step.Of<LineCurve>(static copy => copy.SetEndPoint(copy.PointAtStart))])
            .RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Invalid), true), (fault.Reason, fault.Inner.IsSome));
        Assert.Equal(1d, line.GetLength());
    }
}
