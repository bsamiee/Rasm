#if !WINDOWS
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
#endif
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SubDEditTests {
    private static SubD Caps(MeshFace top) {
        using Mesh mesh = new();
        mesh.Vertices.AddVertices(new BoundingBox(0, 0, 0, 5, 3, 8).GetCorners());
        mesh.Faces.AddFace(3, 2, 1, 0);
        mesh.Faces.AddFace(top);
        mesh.Vertices.CullUnused();
        return SubD.CreateFromMesh(mesh);
    }

    // --- [PATCHING]

    [Theory]
    [InlineData(SubDPatchStyle.Unset)]
    [InlineData((SubDPatchStyle)byte.MaxValue)]
    public async Task AnInvalidHolePatchStyleIsRefusedEvenWithoutTheNativeEditor(SubDPatchStyle style) {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        SubDChain boundary = await RhinoHost.RunAsync(SubDChain.Boundary(caps, caps.Faces.First().EdgeAt(0).Id));
        GeometryEdit.FillHoles patch = new() { Parts = boundary.Edges.Map(static edge => new ComponentIndex(ComponentIndexType.SubdEdge, (int)edge.Edge)), Patch = style };
        _ = await Expect.FailReasonAsync(patch.Run(ModelGrid.Model, caps), RhinoReason.Invalid);
    }

    [Fact]
    public Task AnUnknownExpansionStyleIsRefusedBeforeLoweringTheStrip()
        => Gen.Int.Select(static value => (StripStyle)value)
            .Where(static style => !Enum.IsDefined(style))
            .SampleAsync(static async style => {
                using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1), 2, 1);
                using SubD? cage = SubD.CreateFromMesh(mesh);
                Assert.NotNull(cage);
                uint sharedEdge = Assert.Single(cage.Edges, static edge => edge.FaceCount is 2).Id;
                SubDEdit.Expand expand = new([(sharedEdge, false)], style, new Interval(0.2d, 0.2d));
                _ = await Expect.FailReasonAsync(expand.Run(ModelGrid.Model, cage), RhinoReason.Invalid);
            }, iter: 12, threads: 1);

    // --- [SUBDIVISION]

    [Fact]
    public Task LocalSubdivisionAddsAFacePointOnlyAtTheRequestedPersistentId()
        => Gen.Int[2, 6].Select(ModelGrid.Fraction).SampleAsync(static async (bays, pick) => {
            using Mesh cage = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, bays, 3, 2), bays, 1, 1);
            Assert.NotNull(cage);
            using SubD? source = SubD.CreateFromMesh(cage);
            Assert.NotNull(source);
            SubDFace[] faces = [.. source.Faces];
            SubDFace[] candidates = [.. faces.Where(static (face, ordinal) => face.Id != ordinal)];
            SubDFace target = candidates[(int)(pick * (candidates.Length - 1))];
            Point3d[] centers = [.. faces.Select(static face => face.ControlNetCenterPoint)];
            using EditShapes refined = await RhinoHost.RunAsync(new GeometryEdit.Subdivide { Faces = [target.ComponentIndex()] }.Tracked(ModelGrid.Model, source));
            SubDVertex middle = Assert.Single(Assert.IsType<SubD>(Assert.Single(refined.Values)).Vertices, vertex =>
                centers.Any(center => center.DistanceTo(vertex.ControlNetPoint) <= ModelGrid.Model.Absolute));
            RhinoHost.PointsClose(target.ControlNetCenterPoint, middle.ControlNetPoint, ModelGrid.Model.Absolute);
            Assert.Contains(middle.ComponentIndex(), refined.Added);
            Assert.Equal(centers, source.Faces.Select(static face => face.ControlNetCenterPoint));
        }, iter: 12, threads: 1);

    [Fact]
    public async Task LocalSubdivisionRefusesTwoLevelsWithoutChangingTheSelectedFace() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        SubDFace top = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 8d);
        GeometryEdit.Subdivide request = new() { Faces = [top.ComponentIndex()], Level = 2 };
        _ = await Expect.FailReasonAsync(request.Tracked(ModelGrid.Model, caps), RhinoReason.Unsupported);
        Assert.Equal(4, caps.Faces.Find(top.Id).EdgeCount);
        Assert.Equal(2, caps.Faces.Count);
    }

    [Fact]
    public async Task CopiesOfOneCageSubdividedOnSeveralThreadsMatchTheCopyMadeAlone() {
        using SubD? shared = SubD.CreateSubDBox(new Box(Plane.WorldXY, new Interval(0, 5), new Interval(0, 3), new Interval(0, 8)), SubDEdgeSharpness.CreaseValue, 16, 16, 16);
        Assert.NotNull(shared);
        GeometryEdit.Subdivide divide = new();
        using SubD alone = await RhinoHost.RunAsync(divide.Run<SubD>(ModelGrid.Model, shared));
        SubD[] together = await Fixtures.TogetherAsync([.. Enumerable.Repeat<Func<Task<SubD>>>(() => RhinoHost.RunAsync(divide.Run<SubD>(ModelGrid.Model, shared)), 8)]);
        Assert.All(together, made => {
            using SubD copy = made;
            Assert.Equal(alone.Vertices.Select(static vertex => (vertex.Id, vertex.ControlNetPoint)), copy.Vertices.Select(static vertex => (vertex.Id, vertex.ControlNetPoint)));
        });
    }

#if !WINDOWS
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task AnOffCenterFanReplacesOnlyThePickedCapWithFourTriangles() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        uint top = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 8d).Id;
        Point3d center = new(1, 2, 8);
        SubDEdit.FanFace fan = new(top) { Center = Some(center) };
        using SubD split = await RhinoHost.RunAsync(RhinoHost.Bound(fan.Run<SubD>(ModelGrid.Model, caps)));
        SubDFace bottom = Assert.Single(split.Faces, static face => face.EdgeCount is 4);
        RhinoHost.PointsClose(new Point3d(2.5, 1.5, 0), bottom.ControlNetCenterPoint, ModelGrid.Model.Absolute);
        SubDVertex hub = Assert.Single(split.Vertices, vertex => vertex.ControlNetPoint.DistanceTo(center) <= ModelGrid.Model.Absolute);
        Assert.Equal(4, split.Faces.Count(static face => face.EdgeCount is 3));
        Assert.Equal(4, split.Edges.Count(edge => edge.VertexFrom.Id == hub.Id || edge.VertexTo.Id == hub.Id));
    }

    // --- [TAGS_AND_SYMMETRY]

    [Fact]
    public Task SmoothingMovesEveryLimitCornerInwardAndLeavesTheOriginalSharp()
        => Gen.Int[2, 8].SampleAsync(static async height => {
            Box box = new(Plane.WorldXY, new Interval(0, 5), new Interval(0, 3), new Interval(0, height));
            using SubD? source = SubD.CreateSubDBox(box, SubDEdgeSharpness.CreaseValue, 1, 1, 1);
            Assert.NotNull(source);
            SubDEdit.Tag smooth = new([], SubDEdgeTag.Smooth);
            using SubD rounded = await RhinoHost.RunAsync(RhinoHost.Bound(smooth.Run<SubD>(ModelGrid.Model, source)));
            Assert.All(rounded.Vertices, vertex => {
                Point3d limit = vertex.SurfacePoint();
                double tolerance = ModelGrid.Model.Absolute;
                Assert.InRange(limit.X, tolerance, 5d - tolerance);
                Assert.InRange(limit.Y, tolerance, 3d - tolerance);
                Assert.InRange(limit.Z, tolerance, height - tolerance);
            });
            Assert.All(source.Edges, static edge => Assert.True(edge.IsCrease));
        }, iter: 12, threads: 1);

    [Theory]
    [InlineData(1)]
    [InlineData(-1)]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ReflectionKeepsTheControlNetHalfFacingThePlaneNormal(int direction) {
        using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(-1, 0, 0, 2, 1, 1), 3, 1, 1);
        using SubD source = SubD.CreateFromMesh(mesh);
        Assert.NotNull(source);
        Plane mirror = new(Point3d.Origin, direction * Vector3d.XAxis);
        SubDEdit.Symmetric reflection = new(new SubDSymmetry { Mirror = Some(mirror) });
        using SubD reflected = await RhinoHost.RunAsync(RhinoHost.Bound(reflection.Run<SubD>(ModelGrid.Model, source)));
        int reach = direction > 0 ? 2 : 1;
        Point3d[] expected = [.. from x in Enumerable.Range(-reach, 2 * reach + 1)
                              from y in Enumerable.Range(0, 2)
                              from z in Enumerable.Range(0, 2)
                              select new Point3d(x, y, z)];
        Point3d[] actual = [.. reflected.Vertices.Select(static vertex => vertex.ControlNetPoint)];
        Assert.Equal(expected.Length, actual.Length);
        Assert.All(expected, point => Assert.Contains(actual, found => point.DistanceTo(found) <= ModelGrid.Model.Absolute));
    }
#endif

    // --- [BRIDGING]

    [Fact]
    public async Task ABridgeRefusesTwoStartsOnTheSameBoundary() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        SubDFace bottom = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 0d);
        SubDChain first = await RhinoHost.RunAsync(SubDChain.Boundary(caps, bottom.EdgeAt(0).Id));
        SubDChain second = await RhinoHost.RunAsync(SubDChain.Boundary(caps, bottom.EdgeAt(1).Id));
        SubDEdit.Bridge bridge = new(first, second);
        _ = await Expect.FailReasonAsync(bridge.Run(ModelGrid.Model, caps), RhinoReason.Repeated);
        Assert.Equal(2, caps.Faces.Count);
    }

    [Fact]
    public async Task ABridgeRefusalReportsBothIncompatibleLoopSizesInSelectionOrder() {
        using SubD caps = Caps(new MeshFace(4, 5, 6));
        SubDFace bottom = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 0d);
        SubDFace top = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 8d);
        SubDChain lower = await RhinoHost.RunAsync(SubDChain.Boundary(caps, bottom.EdgeAt(0).Id));
        SubDChain upper = await RhinoHost.RunAsync(SubDChain.Boundary(caps, top.EdgeAt(0).Id));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new SubDEdit.Bridge(lower, upper).Run(ModelGrid.Model, caps), RhinoReason.Mismatched);
        Assert.Equal((4, 3), Assert.IsType<(int, int)>(fault.Subject));
    }

    [Fact]
    public async Task BridgingOppositelyOrientedLoopsPairsTheCorrespondingCorners() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        SubDFace bottom = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 0d);
        SubDFace top = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 8d);
        SubDChain lower = await RhinoHost.RunAsync(SubDChain.Boundary(caps, bottom.EdgeAt(Baseline(bottom)).Id));
        SubDChain upper = await RhinoHost.RunAsync(SubDChain.Boundary(caps, top.EdgeAt(Baseline(top)).Id));
        SubDEdit.Bridge bridge = new(lower, upper);
        using SubD bridged = await RhinoHost.RunAsync(bridge.Run<SubD>(ModelGrid.Model, caps));
        SubDEdge[] connecting = [.. bridged.Edges.Where(static edge => edge.VertexFrom.ControlNetPoint.Z != edge.VertexTo.ControlNetPoint.Z)];
        Assert.Equal(4, connecting.Length);
        Assert.All(connecting, static edge => {
            Point3d from = edge.VertexFrom.ControlNetPoint;
            Point3d to = edge.VertexTo.ControlNetPoint;
            Assert.Equal((from.X, from.Y), (to.X, to.Y));
        });
        Assert.True(bridged.IsSolid);
        Assert.False(caps.IsSolid);

        static int Baseline(SubDFace face)
            => Enumerable.Range(0, face.EdgeCount).Single(index =>
                face.EdgeAt(index) is { VertexFrom.ControlNetPoint.Y: 0d, VertexTo.ControlNetPoint.Y: 0d });
    }
}
