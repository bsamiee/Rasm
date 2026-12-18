using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SubDEditTests {

    // --- [PATCHING]

    [Theory]
    [InlineData(SubDPatchStyle.Unset)]
    [InlineData((SubDPatchStyle)byte.MaxValue)]
    public async Task AnInvalidHolePatchStyleIsRefusedEvenWithoutTheNativeEditor(SubDPatchStyle style) {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        SubDChain boundary = Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(caps, new ChainSeed.Boundary(caps.Faces.First().EdgeAt(0).Id))));
        SubDEdit.Patch patch = new(boundary.Edges.Map(static edge => edge.Edge)) { Style = style };
        _ = await Expect.FailReasonAsync(patch.Run(ModelGrid.Model, caps), RhinoReason.Invalid);
    }

    [Fact]
    public Task AnUnknownExpansionStyleIsRefusedBeforeLoweringTheStrip()
        => Gen.Int.Select(static value => (StripStyle)value)
            .Where(static style => !Enum.IsDefined(style))
            .SampleAsync(static async style => {
                using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1), 2, 1);
                using SubD cage = SubD.CreateFromMesh(mesh) ?? throw NotNullException.ForNullValue();
                uint sharedEdge = Assert.Single(cage.Edges, static edge => edge.FaceCount is 2).Id;
                SubDEdit.Expand expand = new([(sharedEdge, false)], style, 0.2d);
                _ = await Expect.FailReasonAsync(expand.Run(ModelGrid.Model, cage), RhinoReason.Invalid);
            }, iter: 12, threads: 1);

    // --- [SUBDIVISION]

    [Fact]
    public Task LocalSubdivisionAddsAFacePointOnlyAtTheRequestedPersistentId()
        => Gen.Int[2, 6].Select(ModelGrid.Fraction).SampleAsync(static async (bays, pick) => {
            using Mesh cage = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, bays, 3, 2), bays, 1, 1);
            using SubD source = SubD.CreateFromMesh(cage) ?? throw NotNullException.ForNullValue();
            SubDFace[] faces = [.. source.Faces];
            SubDFace[] candidates = [.. faces.Where(static (face, ordinal) => face.Id != ordinal)];
            SubDFace target = candidates[(int)(pick * (candidates.Length - 1))];
            Point3d[] centers = [.. faces.Select(static face => face.ControlNetCenterPoint)];
            (SubD refined, Seq<ComponentIndex> added) = await RhinoHost.RunAsync(
                new SubDEdit.Subdivide { Faces = [target.Id] }.Adding(ModelGrid.Model, source));
            using SubD owned = refined;
            SubDVertex middle = Assert.Single(owned.Vertices, vertex =>
                centers.Any(center => center.DistanceTo(vertex.ControlNetPoint) <= ModelGrid.Model.Absolute));
            RhinoHost.PointsClose(target.ControlNetCenterPoint, middle.ControlNetPoint, ModelGrid.Model.Absolute);
            Assert.Contains(middle.ComponentIndex(), added);
            Assert.Equal(centers, source.Faces.Select(static face => face.ControlNetCenterPoint));
        }, iter: 12, threads: 1);

    [Fact]
    public async Task LocalSubdivisionRefusesTwoLevelsWithoutChangingTheSelectedFace() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        SubDFace top = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 8d);
        SubDEdit.Subdivide request = new() { Faces = [top.Id], Level = 2 };
        _ = await Expect.FailReasonAsync(request.Adding(ModelGrid.Model, caps), RhinoReason.Unsupported);
        Assert.Equal(4, caps.Faces.Find(top.Id).EdgeCount);
        Assert.Equal(2, caps.Faces.Count);
    }

#if !WINDOWS
    [Fact]
    public async Task AnOffCenterFanReplacesOnlyThePickedCapWithFourTriangles() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        uint top = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 8d).Id;
        Point3d center = new(1, 2, 8);
        SubDEdit.FanFace fan = new(top) { Center = Some(center) };
        using SubD split = await RhinoHost.RunAsync(RhinoHost.Bound(fan.Run(ModelGrid.Model, caps).Bind(static shapes => shapes.Only)));
        SubDFace bottom = Assert.Single(split.Faces, static face => face.EdgeCount is 4);
        RhinoHost.PointsClose(new Point3d(2.5, 1.5, 0), bottom.ControlNetCenterPoint, ModelGrid.Model.Absolute);
        SubDVertex hub = Assert.Single(split.Vertices, vertex => vertex.ControlNetPoint.DistanceTo(center) <= ModelGrid.Model.Absolute);
        Assert.Equal(4, split.Faces.Count(static face => face.EdgeCount is 3));
        Assert.Equal(4, split.Edges.Count(edge => edge.VertexFrom.Id == hub.Id || edge.VertexTo.Id == hub.Id));
    }

    // --- [SMOOTHING]

    [Fact]
    public Task SmoothingMovesEveryLimitCornerInwardAndLeavesTheOriginalSharp()
        => Gen.Int[2, 8].SampleAsync(static async height => {
            Box box = new(Plane.WorldXY, new Interval(0, 5), new Interval(0, 3), new Interval(0, height));
            using SubD source = SubD.CreateSubDBox(box, SubDEdgeSharpness.CreaseValue, 1, 1, 1) ?? throw NotNullException.ForNullValue();
            SubDEdit.Tag smooth = new([], SubDEdgeTag.Smooth);
            using SubD rounded = await RhinoHost.RunAsync(RhinoHost.Bound(smooth.Run(ModelGrid.Model, source).Bind(static shapes => shapes.Only)));
            Assert.All(rounded.Vertices, vertex => {
                Point3d limit = vertex.SurfacePoint();
                double tolerance = ModelGrid.Model.Absolute;
                Assert.InRange(limit.X, tolerance, 5d - tolerance);
                Assert.InRange(limit.Y, tolerance, 3d - tolerance);
                Assert.InRange(limit.Z, tolerance, height - tolerance);
            });
            Assert.All(source.Edges, static edge => Assert.True(edge.IsCrease));
        }, iter: 12, threads: 1);

    // --- [REFLECTION]

    [Theory]
    [InlineData(1)]
    [InlineData(-1)]
    public async Task ReflectionKeepsTheControlNetHalfFacingThePlaneNormal(int direction) {
        using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(-1, 0, 0, 2, 1, 1), 3, 1, 1);
        using SubD source = SubD.CreateFromMesh(mesh);
        Assert.NotNull(source);
        Plane mirror = new(Point3d.Origin, direction * Vector3d.XAxis);
        SubDEdit.Symmetric reflection = new(new SubDSymmetry.Reflection(mirror));
        Point3d[] front = [.. source.Vertices.Select(static vertex => vertex.ControlNetPoint).Where(point => mirror.DistanceTo(point) > ModelGrid.Model.Absolute)];
        using SubD reflected = await RhinoHost.RunAsync(RhinoHost.Bound(reflection.Run(ModelGrid.Model, source).Bind(static shapes => shapes.Only)));
        Point3d[] actual = [.. reflected.Vertices.Select(static vertex => vertex.ControlNetPoint)];
        Transform flip = Transform.Mirror(mirror);
        Assert.All(front, point => {
            Assert.Contains(point, actual);
            Assert.Contains(flip * point, actual);
        });
        Assert.Equal(front.Length, actual.Count(point => mirror.DistanceTo(point) < -ModelGrid.Model.Absolute));
    }
#endif

    // --- [BRIDGING]

    [Fact]
    public async Task ABridgeRefusesTwoStartsOnTheSameBoundary() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        SubDFace bottom = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 0d);
        SubDChain first = Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(caps, new ChainSeed.Boundary(bottom.EdgeAt(0).Id))));
        SubDChain second = Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(caps, new ChainSeed.Boundary(bottom.EdgeAt(1).Id))));
        SubDEdit.Bridge bridge = new(first, second);
        _ = await Expect.FailReasonAsync(bridge.Run(ModelGrid.Model, caps), RhinoReason.Repeated);
        Assert.Equal(2, caps.Faces.Count);
    }

    [Fact]
    public async Task ABridgeRefusalReportsBothIncompatibleLoopSizesInSelectionOrder() {
        using SubD caps = Caps(new MeshFace(4, 5, 6));
        SubDFace bottom = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 0d);
        SubDFace top = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 8d);
        SubDChain lower = Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(caps, new ChainSeed.Boundary(bottom.EdgeAt(0).Id))));
        SubDChain upper = Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(caps, new ChainSeed.Boundary(top.EdgeAt(0).Id))));
        SubDEdit.Bridge bridge = new(lower, upper);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(bridge.Run(ModelGrid.Model, caps), RhinoReason.Mismatched);
        Assert.Equal((4, 3), Assert.IsType<(int, int)>(fault.Subject));
    }

    [Fact]
    public async Task BridgingOppositelyOrientedLoopsPairsTheCorrespondingCorners() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        SubDFace bottom = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 0d);
        SubDFace top = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 8d);
        SubDChain lower = Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(caps, new ChainSeed.Boundary(bottom.EdgeAt(Baseline(bottom)).Id))));
        SubDChain upper = Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(caps, new ChainSeed.Boundary(top.EdgeAt(Baseline(top)).Id))));
        SubDEdit.Bridge bridge = new(lower, upper);
        using SubD bridged = await RhinoHost.RunAsync(bridge.Run(ModelGrid.Model, caps).Bind(static made => made.Only));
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

    // --- [CAPS]

    private static SubD Caps(MeshFace top) {
        using Mesh mesh = new();
        mesh.Vertices.AddVertices([new Point3d(0, 0, 0), new Point3d(5, 0, 0), new Point3d(5, 3, 0), new Point3d(0, 3, 0),
            new Point3d(0, 0, 8), new Point3d(5, 0, 8), new Point3d(5, 3, 8), new Point3d(0, 3, 8)]);
        mesh.Faces.AddFace(3, 2, 1, 0);
        mesh.Faces.AddFace(top);
        mesh.Vertices.CullUnused();
        return SubD.CreateFromMesh(mesh);
    }
}
