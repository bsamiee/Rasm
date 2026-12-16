using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Editing;

public sealed class EditStageTests {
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
    public async Task DerivedStepFailingWithAFaultKeepsItsReasonAtTheStepPosition() {
        using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
        Fault<RhinoReason> fault = (await EditStage.InPlace<LineCurve>().Apply(line, [
            Step.Of<LineCurve>(static _ => true),
            Step.Then<LineCurve>(static held => IO.fail<LineCurve>(Fault.Of(RhinoReason.OutOfRange, held.GetLength())))]).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((RhinoReason.OutOfRange, Some(1), (object?)1d), (fault.Reason, fault.Index, fault.Subject));
    }

    [Fact]
    public async Task DerivedStepFailingWithAnotherErrorIsDeclinedAtItsPositionWithTheErrorInside() {
        using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
        Error inner = Error.New(nameof(DerivedStepFailingWithAnotherErrorIsDeclinedAtItsPositionWithTheErrorInside));
        Fault<RhinoReason> fault = (await EditStage.InPlace<LineCurve>().Apply(line, [
            Step.Of<LineCurve>(static _ => true),
            Step.Of<LineCurve>(static _ => true),
            Step.Then<LineCurve>(_ => IO.fail<LineCurve>(inner))]).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((RhinoReason.Declined, Some(2), Some(inner)), (fault.Reason, fault.Index, fault.Inner));
    }

    [Fact]
    public async Task GeometryStageFailsAsInvalidOnAnInvalidResultAndLeavesTheLiveGeometry() {
        using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
        Fault<RhinoReason> fault = (await EditStage.Geometry<LineCurve>().Apply(line, [Step.Of<LineCurve>(static copy => copy.SetEndPoint(copy.PointAtStart))]).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((RhinoReason.Invalid, true), (fault.Reason, fault.Inner.IsSome));
        Assert.Equal((true, 1.0), (line.IsValid, line.GetLength()));
    }

    [Fact]
    public void MixedComponentsReportEveryBadPositionAgainstItsOwnHostTable()
        => Gen.Int[1, 5].Select(Gen.Int[1, 5], Gen.Int[1, 5]).Sample(static (x, y, z) => {
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 1, 1, 1), x, y, z);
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

    [Fact]
    public void OpenExtrusionHasNoCapComponents() {
        using Curve profile = new Circle(Plane.WorldXY, 2).ToNurbsCurve();
        using Extrusion? created = Extrusion.Create(profile, 5d, cap: false);
        Extrusion extrusion = Assert.IsType<Extrusion>(created);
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
        using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 1, 1, 1), 2, 1, 1);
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
