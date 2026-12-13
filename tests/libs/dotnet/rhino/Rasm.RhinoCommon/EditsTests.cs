using CsCheck;
using Xunit;

namespace Rasm.RhinoCommon.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class EditsTests {

    // --- [STEPS]

    [Fact]
    public Task StepsRunInOrderAndTheFirstDeclinedStepStopsAtItsPosition()
        => Gen.Bool.Array[1, 8].SampleAsync(static async outcomes => {
            Atom<Seq<int>> ran = Atom(Seq<int>());
            using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
            Seq<bool> accepted = toSeq(outcomes);
            Option<int> declined = accepted.Map(static (accepts, at) => (Accepts: accepts, At: at)).Find(static step => !step.Accepts).Map(static step => step.At);
            Fin<LineCurve> edited = await RhinoHost.RunSafeAsync(
                Edits.Apply(Stage.InPlace<LineCurve>(), line, accepted.Map((accepts, at) => Step.Of<LineCurve>(_ => {
                    ran.Swap(held => held.Add(at));
                    return accepts;
                }))));
            Assert.Equal(toSeq(Enumerable.Range(0, declined.Map(static at => at + 1).IfNone(noneValue: outcomes.Length))), ran.Value);
            Assert.Equal(
                declined.Map(static at => (Some(RhinoReason.Declined), Some(at))),
                edited.Match(Succ: static _ => Option<(Option<RhinoReason>, Option<int>)>.None, Fail: static error => Assert.IsType<Fault<RhinoReason>>(error) switch { var fault => Some((fault.Reason, fault.Index)) }));
            Assert.True(edited.Map(held => ReferenceEquals(held, line)).IfFail(static _ => true));
        });

    [Fact]
    public async Task DerivedStepFailingWithAFaultKeepsItsReasonAtTheStepPosition() {
        using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
        Fault<RhinoReason> fault = (await Edits.Apply(Stage.InPlace<LineCurve>(), line, [
            Step.Of<LineCurve>(static _ => true),
            Step.Derived<LineCurve>(static held => IO.fail<LineCurve>(Fault.Of(RhinoReason.OutOfRange, held.GetLength())))]).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((RhinoReason.OutOfRange, Some(1), (object?)1d), (fault.Reason, fault.Index, fault.Subject));
    }

    [Fact]
    public async Task DerivedStepFailingWithAnotherErrorIsDeclinedAtItsPositionWithTheErrorInside() {
        using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
        Error inner = Error.New(nameof(DerivedStepFailingWithAnotherErrorIsDeclinedAtItsPositionWithTheErrorInside));
        Fault<RhinoReason> fault = (await Edits.Apply(Stage.InPlace<LineCurve>(), line, [
            Step.Of<LineCurve>(static _ => true),
            Step.Of<LineCurve>(static _ => true),
            Step.Derived<LineCurve>(_ => IO.fail<LineCurve>(inner))]).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((RhinoReason.Declined, Some(2), Some(inner)), (fault.Reason, fault.Index, fault.Inner));
    }

    [Fact]
    public async Task GeometryStageFailsAsInvalidOnAnInvalidResultAndLeavesTheLiveGeometry() {
        using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
        Fault<RhinoReason> fault = (await Edits.Apply(Stage.Geometry<LineCurve>(), line, [Step.Of<LineCurve>(static copy => copy.SetEndPoint(copy.PointAtStart))]).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((RhinoReason.Invalid, true), (fault.Reason, fault.Inner.IsSome));
        Assert.Equal((true, 1.0), (line.IsValid, line.GetLength()));
    }

    // --- [COMPONENTS]

    [Fact]
    public void ComponentsOutsideTheGeometryOrOfAnotherKindFailAtEachPosition()
        => Gen.Bool.Select(Gen.OneOf(s_kinds).Select(Gen.Int[-3, 15], static (kind, index) => new ComponentIndex(kind, index)).Array[1, 8]).Sample(static (solid, components) => {
            using Brep brep = new Box(new BoundingBox(0, 0, 0, 1, 1, 1)).ToBrep();
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 1, 1, 1), 1, 1, 1);
            GeometryBase geometry = solid ? brep : mesh;
            HashMap<ComponentIndexType, int> counts = solid ? s_brepCounts : s_meshCounts;
            Seq<(Option<RhinoReason>, Option<int>)> expected = toSeq(components).Map((component, at) => counts.Find(component.ComponentIndexType).Match(
                Some: count => component.Index >= 0 && component.Index < count ? Option<(Option<RhinoReason>, Option<int>)>.None : Some((Some(RhinoReason.OutOfRange), Some(at))),
                None: () => Some((Some(RhinoReason.Mismatched), Some(at))))).Somes().Strict();
            Assert.Equal(
                expected,
                geometry.Within(toSeq(components)).Match(Succ: static _ => Seq<(Option<RhinoReason>, Option<int>)>(), Fail: static error => error.AsIterable().Map(static each => Assert.IsType<Fault<RhinoReason>>(each) switch { var fault => (fault.Reason, fault.Index) }).ToSeq().Strict()));
        });

    [Theory]
    [InlineData(ComponentIndexType.BrepVertex, 7)]
    [InlineData(ComponentIndexType.BrepEdge, 11)]
    [InlineData(ComponentIndexType.BrepFace, 5)]
    [InlineData(ComponentIndexType.BrepTrim, 23)]
    [InlineData(ComponentIndexType.BrepLoop, 5)]
    public void BoxBrepComponentBoundsIncludeBothEndpoints(ComponentIndexType kind, int last) {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 1, 2, 3)).ToBrep();
        AssertComponentBounds(box, kind, 0, last);
    }

    [Theory]
    [InlineData(ComponentIndexType.MeshVertex, 3)]
    [InlineData(ComponentIndexType.MeshTopologyVertex, 3)]
    [InlineData(ComponentIndexType.MeshTopologyEdge, 4)]
    [InlineData(ComponentIndexType.MeshFace, 1)]
    [InlineData(ComponentIndexType.MeshNgon, 0)]
    public void TwoTrianglesInOneNgonHaveDistinctMeshComponentBounds(ComponentIndexType kind, int last) {
        using Mesh mesh = TriangulatedQuad();
        AssertComponentBounds(mesh, kind, 0, last);
    }

    [Fact]
    public void PolycurveSegmentsAreIndexedFromZero() {
        using PolyCurve curve = new();
        Assert.True(curve.Append(new Line(Point3d.Origin, new Point3d(2, 0, 0))));
        Assert.True(curve.Append(new Line(new Point3d(2, 0, 0), new Point3d(2, 3, 0))));
        AssertComponentBounds(curve, ComponentIndexType.PolycurveSegment, 0, 1);
    }

    [Fact]
    public void PointCloudPointsAreIndexedFromZero() {
        using PointCloud cloud = new([Point3d.Origin, new Point3d(1, 2, 3), new Point3d(-1, 4, 2)]);
        AssertComponentBounds(cloud, ComponentIndexType.PointCloudPoint, 0, 2);
    }

    [Fact]
    public void HatchCountsBothOuterAndInnerBoundaryLoops() {
        using Curve outer = new Circle(Plane.WorldXY, 3).ToNurbsCurve();
        using Curve inner = new Circle(Plane.WorldXY, 1).ToNurbsCurve();
        using Hatch hatch = Assert.Single(Hatch.Create([outer, inner], 0, 0d, 1d, ModelGrid.Model.Absolute));
        AssertComponentBounds(hatch, ComponentIndexType.HatchLoop, 0, 1);
    }

    [Theory]
    [InlineData(ComponentIndexType.ExtrusionBottomProfile, 0, 0)]
    [InlineData(ComponentIndexType.ExtrusionTopProfile, 0, 0)]
    [InlineData(ComponentIndexType.ExtrusionWallSurface, 0, 0)]
    [InlineData(ComponentIndexType.ExtrusionWallEdge, 0, 1)]
    [InlineData(ComponentIndexType.ExtrusionCapSurface, 0, 1)]
    [InlineData(ComponentIndexType.ExtrusionPath, -1, 1)]
    public void CappedCircularExtrusionHasOneProfileAndTwoCaps(ComponentIndexType kind, int first, int last) {
        using Curve profile = new Circle(Plane.WorldXY, 2).ToNurbsCurve();
        using Extrusion extrusion = Extrusion.Create(profile, 5d, cap: true);
        Assert.NotNull(extrusion);
        Assert.True(extrusion.IsCappedAtBottom && extrusion.IsCappedAtTop);
        AssertComponentBounds(extrusion, kind, first, last);
    }

    [Fact]
    public void OpenExtrusionHasNoCapComponents() {
        using Curve profile = new Circle(Plane.WorldXY, 2).ToNurbsCurve();
        using Extrusion extrusion = Extrusion.Create(profile, 5d, cap: false);
        Assert.NotNull(extrusion);
        Assert.False(extrusion.IsCappedAtBottom || extrusion.IsCappedAtTop);
        Assert.Equal(
            new[] { (Some(RhinoReason.OutOfRange), Some(0)), (Some(RhinoReason.OutOfRange), Some(1)) },
            extrusion.Within(ComponentIndexType.ExtrusionCapSurface, [0, 1]).RequireFailure().Failures<Fault<RhinoReason>>().Map(static fault => (fault.Reason, fault.Index)));
    }

    [Theory]
    [InlineData(ComponentIndexType.SubdVertex)]
    [InlineData(ComponentIndexType.SubdEdge)]
    [InlineData(ComponentIndexType.SubdFace)]
    public void SubDComponentsUseTheirNativePositiveIdsNotZeroBasedOffsets(ComponentIndexType kind) {
        using Mesh mesh = TriangulatedQuad();
        using SubD subd = SubD.CreateFromMesh(mesh);
        Assert.NotNull(subd);
        Seq<int> ids = kind switch {
            ComponentIndexType.SubdVertex => toSeq(subd.Vertices.Select(static vertex => checked((int)vertex.Id))),
            ComponentIndexType.SubdEdge => toSeq(subd.Edges.Select(static edge => checked((int)edge.Id))),
            ComponentIndexType.SubdFace => toSeq(subd.Faces.Select(static face => checked((int)face.Id))),
            _ => throw new ArgumentOutOfRangeException(nameof(kind)),
        };
        Assert.NotEmpty(ids);
        Assert.All(ids, static id => Assert.True(id > 0));
        Assert.Equal(ids, subd.Within(kind, ids).ThrowIfFail());
        Assert.Equal(
            new[] { (Some(RhinoReason.OutOfRange), Some(0)), (Some(RhinoReason.OutOfRange), Some(1)) },
            subd.Within(kind, [0, int.MaxValue]).RequireFailure().Failures<Fault<RhinoReason>>().Map(static fault => (fault.Reason, fault.Index)));
    }

    [Theory]
    [InlineData(ComponentIndexType.InvalidType)]
    [InlineData(ComponentIndexType.NoType)]
    [InlineData(ComponentIndexType.InstanceDefinitionPart)]
    [InlineData(ComponentIndexType.GroupMember)]
    [InlineData(ComponentIndexType.DimLinearPoint)]
    [InlineData(ComponentIndexType.DimRadialPoint)]
    [InlineData(ComponentIndexType.DimAngularPoint)]
    [InlineData(ComponentIndexType.DimOrdinatePoint)]
    [InlineData(ComponentIndexType.DimTextPoint)]
    [InlineData(ComponentIndexType.DimCentermarkPoint)]
    [InlineData(ComponentIndexType.DimLeaderPoint)]
    public void NonGeometryComponentKindsAreMismatched(ComponentIndexType kind) {
        using LineCurve line = new(Point3d.Origin, new Point3d(2, 0, 0));
        Fault<RhinoReason> fault = line.Within(kind, [0]).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Mismatched), Some(0)), (fault.Reason, fault.Index));
    }

    private static void AssertComponentBounds(GeometryBase geometry, ComponentIndexType kind, int first, int last) {
        Assert.True(geometry.IsValidWithLog(out string log), log);
        Seq<int> accepted = toSeq(Enumerable.Range(first, last - first + 1).Reverse());
        Assert.Equal(accepted, geometry.Within(kind, accepted).ThrowIfFail());
        Assert.Equal(
            new[] { (Some(RhinoReason.OutOfRange), Some(0)), (Some(RhinoReason.OutOfRange), Some(2)) },
            geometry.Within(kind, [first - 1, last, last + 1]).RequireFailure().Failures<Fault<RhinoReason>>().Map(static fault => (fault.Reason, fault.Index)));
        using LineCurve unrelated = new(Point3d.Origin, new Point3d(1, 0, 0));
        Assert.Equal(RhinoReason.Mismatched, unrelated.Within(kind, [first]).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    private static Mesh TriangulatedQuad() {
        Mesh mesh = new();
        mesh.Vertices.AddVertices([Point3d.Origin, new Point3d(2, 0, 0), new Point3d(2, 3, 0), new Point3d(0, 3, 0)]);
        Assert.Equal(0, mesh.Faces.AddFace(0, 1, 2));
        Assert.Equal(1, mesh.Faces.AddFace(0, 2, 3));
        Assert.Equal(0, mesh.Ngons.AddNgon(MeshNgon.Create([0, 1, 2, 3], [0, 1])));
        return mesh;
    }

    // --- [GENERATORS]

    private static readonly HashMap<ComponentIndexType, int> s_brepCounts = HashMap((ComponentIndexType.BrepFace, 6), (ComponentIndexType.BrepEdge, 12), (ComponentIndexType.BrepVertex, 8));

    private static readonly HashMap<ComponentIndexType, int> s_meshCounts = HashMap((ComponentIndexType.MeshFace, 6), (ComponentIndexType.MeshTopologyEdge, 12), (ComponentIndexType.MeshTopologyVertex, 8));

    private static readonly ComponentIndexType[] s_kinds = [.. s_brepCounts.Keys, .. s_meshCounts.Keys];
}
