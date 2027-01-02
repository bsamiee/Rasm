using CsCheck;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StepTests {
    [Fact]
    public void TransparentRgbIsDistinctFromTheRhinoUnsetColor() {
        System.Drawing.Color red = System.Drawing.Color.FromArgb(0, System.Drawing.Color.Red);
        System.Drawing.Color black = System.Drawing.Color.FromArgb(0, System.Drawing.Color.Black);
        Assert.Equal(Some(red), Conversions.Present(red));
        Assert.False(Conversions.Same(red, black));
        Assert.False(Conversions.Same(System.Drawing.Color.Empty, black));
        Assert.True(Conversions.Same(System.Drawing.Color.Empty, System.Drawing.Color.FromArgb(System.Drawing.Color.Transparent.ToArgb())));
    }

    [Fact]
    public void OnlyProperRotationsHaveTurnsIncludingNearHalfTurns() {
        Transform shear = Transform.Identity with { M01 = 0.5d };
        _ = Expect.FailedReason(Conversions.Turn(shear), RhinoReason.Invalid);
        _ = Expect.FailedReason(Conversions.Turn(Transform.Mirror(Plane.WorldXY)), RhinoReason.Invalid);
        _ = Expect.FailedReason(Conversions.Turn(Transform.Scale(Plane.WorldXY, 1d, 2d, 1d)), RhinoReason.Invalid);
        Transform rotation = Transform.Rotation(double.DegreesToRadians(179.99d), Vector3d.ZAxis, Point3d.Origin);
        Assert.True(Conversions.Turn(rotation).ThrowIfFail().IsValid);
    }

    [Fact]
    public async Task MirroringPreservesTheCappedExtrusionAndItsOutwardProfile() {
        using Extrusion? source = Extrusion.CreateCylinderExtrusion(new Cylinder(new Circle(Plane.WorldXY, 2), 5), capBottom: true, capTop: true);
        Assert.NotNull(source);
        using Extrusion reflected = await RhinoHost.RunAsync(EditStage.Geometry<Extrusion>().Apply(source, [Step.Transformed<Extrusion>(Transform.Mirror(Plane.WorldYZ))]));
        using Brep? solid = reflected.ToBrep(splitKinkyFaces: false);
        Assert.NotNull(solid);
        Assert.Equal(BrepSolidOrientation.Outward, solid.SolidOrientation);
    }

    [Fact]
    public async Task ReflectionUsesTheWindingAfterAFlipEvenWhenTheCachedSolidWasOutward() {
        using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 1, 1, 1), 1, 1, 1);
        Assert.NotNull(mesh);
        Assert.Equal(1, mesh.SolidOrientation());
        mesh.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true, ngonsBoundaryDirection: true);
        using Mesh reflected = await RhinoHost.RunAsync(EditStage.Geometry<Mesh>().Apply(mesh, [Step.Transformed<Mesh>(Transform.Mirror(Plane.WorldYZ))]));
        using VolumeMassProperties? mass = VolumeMassProperties.Compute(reflected);
        Assert.NotNull(mass);
        Assert.True(mass.Volume > 0d);
    }

    [Fact]
    public void MixedComponentRequestsReportEveryBadPositionAgainstItsOwnTable()
        => Gen.Int[1, 5].Select(Gen.Int[1, 5], Gen.Int[1, 5]).Sample(static (x, y, z) => {
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 1, 1, 1), x, y, z);
            Assert.NotNull(mesh);
            int faces = 2 * (x * y + x * z + y * z);
            Seq<ComponentIndex> requested = [
                new(ComponentIndexType.MeshFace, faces - 1),
                new(ComponentIndexType.MeshFace, faces),
                new(ComponentIndexType.MeshTopologyEdge, mesh.TopologyEdges.Count - 1),
                new(ComponentIndexType.BrepFace, 0),
                new(ComponentIndexType.MeshVertex, mesh.Vertices.Count - 1),
                new(ComponentIndexType.MeshTopologyVertex, -1),
                new(ComponentIndexType.MeshTopologyEdge, mesh.TopologyEdges.Count),
            ];

            Assert.Equal(new[] {
                (Some(RhinoReason.OutOfRange), Some(1)),
                (Some(RhinoReason.Mismatched), Some(3)),
                (Some(RhinoReason.OutOfRange), Some(5)),
                (Some(RhinoReason.OutOfRange), Some(6)),
            }, mesh.Within(requested).RequireFailure().Failures<Fault<RhinoReason>>().Map(static fault => (fault.Reason, fault.Index)));
        });

    [Theory]
    [InlineData(false, false, new[] { 0, 1, 2, 3 })]
    [InlineData(true, false, new[] { 0, 2, 3 })]
    [InlineData(false, true, new[] { 0, 1, 3 })]
    [InlineData(true, true, new[] { 0, 3 })]
    public void CapZeroIsTheBottomAndCapOneIsTheTop(bool bottom, bool top, int[] rejected) {
        using Extrusion? created = Extrusion.CreateCylinderExtrusion(new Cylinder(new Circle(Plane.WorldXY, 2), 5), bottom, top);
        Extrusion extrusion = Assert.IsType<Extrusion>(created);
        Error failure = extrusion.Within(ComponentIndexType.ExtrusionCapSurface, [-1, 0, 1, 2]).RequireFailure();
        Assert.Equal(rejected.Select(static index => (Some(RhinoReason.OutOfRange), Some(index))),
            failure.Failures<Fault<RhinoReason>>().Map(static fault => (fault.Reason, fault.Index)));
    }

    [Theory]
    [InlineData(ComponentIndexType.SubdVertex)]
    [InlineData(ComponentIndexType.SubdEdge)]
    [InlineData(ComponentIndexType.SubdFace)]
    public void SubdivisionComponentIdsAreValidatedAgainstTopology(ComponentIndexType kind) {
        using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 1, 1, 1), 2, 1, 1);
        Assert.NotNull(mesh);
        using SubD? created = SubD.CreateFromMesh(mesh);
        SubD subd = Assert.IsType<SubD>(created);
        Seq<int> ids = kind switch {
            ComponentIndexType.SubdVertex => toSeq(subd.Vertices.Select(static vertex => checked((int)vertex.Id))),
            ComponentIndexType.SubdEdge => toSeq(subd.Edges.Select(static edge => checked((int)edge.Id))),
            ComponentIndexType.SubdFace => toSeq(subd.Faces.Select(static face => checked((int)face.Id))),
            _ => throw new ArgumentOutOfRangeException(nameof(kind)),
        };
        Seq<int> requested = ids.Add(0).Add(int.MaxValue);
        Assert.Equal(new[] {
            (Some(RhinoReason.OutOfRange), Some(ids.Count)),
            (Some(RhinoReason.OutOfRange), Some(ids.Count + 1)),
        }, subd.Within(kind, requested).RequireFailure().Failures<Fault<RhinoReason>>().Map(static fault => (fault.Reason, fault.Index)));
    }
}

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
