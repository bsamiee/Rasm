using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Editing;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ComponentIndicesTests {

    // --- [MIXED_COMPONENTS]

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

    // --- [EXTRUSION_CAPS]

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

    // --- [SUBDIVISION_IDS]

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
