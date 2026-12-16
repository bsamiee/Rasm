using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class SubDTests {
#if !WINDOWS
    [Fact]
    public async Task LimitPatchesKeepThePersistentFaceIdOfEachSeparatedCap() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        LimitPatches convert = new(SubD.NurbsSurfaceType.Large);
        using LimitShapes patches = await RhinoHost.RunAsync(RhinoHost.Bound(convert.Run(ModelGrid.Model, caps)));
        Assert.Equal(caps.Faces.Select(static face => face.Id).Order(), patches.At.Select(static address => address.Face).Order());
        Assert.Equal(patches.At.Count, patches.Values.Count);
        Assert.All(patches.Values, (patch, index) => {
            uint owner = patches.At[index].Face;
            double height = caps.Faces.Single(face => face.Id == owner).ControlNetCenterPoint.Z;
            BoundingBox bounds = patch.GetBoundingBox(accurate: true);
            Assert.Equal(height, bounds.Min.Z, ModelGrid.Model.Absolute);
            Assert.Equal(height, bounds.Max.Z, ModelGrid.Model.Absolute);
        });
    }
#endif

    [Fact]
    public Task LocalSubdivisionAddsAFacePointOnlyAtTheRequestedPersistentId()
        => Gen.Int[2, 6].Select(ModelGrid.Fraction).SampleAsync(static async (bays, pick) => {
            using Mesh cage = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, bays, 3, 2), bays, 1, 1);
            using SubD source = SubD.CreateFromMesh(cage);
            SubDFace[] faces = [.. source.Faces];
            SubDFace[] candidates = [.. faces.Where(static (face, ordinal) => face.Id != ordinal)];
            SubDFace target = candidates[(int)(pick * (candidates.Length - 1))];
            Point3d[] centers = [.. faces.Select(static face => face.ControlNetCenterPoint)];
            (SubD value, Seq<ComponentIndex> added) = await RhinoHost.RunAsync(
                new SubDEdit.Subdivide { Faces = [target.Id] }.Adding(ModelGrid.Model, source));
            using SubD refined = value;
            SubDVertex middle = Assert.Single(refined.Vertices, vertex =>
                centers.Any(center => center.DistanceTo(vertex.ControlNetPoint) <= ModelGrid.Model.Absolute));
            RhinoHost.PointsClose(target.ControlNetCenterPoint, middle.ControlNetPoint, ModelGrid.Model.Absolute);
            Assert.Contains(middle.ComponentIndex(), added);
            Assert.Equal(centers, source.Faces.Select(static face => face.ControlNetCenterPoint));
        }, iter: 12);

    [Fact]
    public async Task TwoLevelsOnOneFaceAreRefusedBeforeEitherCapIsSubdivided() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        SubDFace top = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z == 8d);
        SubDEdit.Subdivide request = new() { Faces = [top.Id], Level = 2 };
        _ = await Expect.FailReasonAsync(request.Adding(ModelGrid.Model, caps), RhinoReason.Unsupported);
        Assert.Equal((2, 8, 8), (caps.Faces.Count, caps.Edges.Count, caps.Vertices.Count));
    }

    [Fact]
    public async Task ExtractedEdgesFollowTheLimitSurfaceAndKeepTheirOriginalIdsBeforeTheFirstRedraw() {
        using Mesh cage = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 2, 2, 1);
        using SubD source = SubD.CreateFromMesh(cage);
        using Shapes<Curve> curves = await RhinoHost.RunAsync(new EdgeCurves(new EdgeFilter.All()).Run(ModelGrid.Model, source));
        source.UpdateSurfaceMeshCache(false);
        using Shapes<Curve> limit = new([.. source.DuplicateEdgeCurves()]);
        Assert.Equal(source.Edges.Select(static edge => edge.ComponentIndex().Index).Order(), curves.Sources.Select(static row => Assert.Single(row)).Order());
        Assert.Equal(curves.Sources.Count, curves.Values.Count);
        Assert.All(curves.Values, (curve, index) => {
            SubDEdge edge = source.Edges.Find(Assert.Single(curves.Sources[index]));
            Point3d start = edge.VertexFrom.SurfacePoint();
            Point3d end = edge.VertexTo.SurfacePoint();
            double tolerance = ModelGrid.Model.Absolute;
            bool reversed = curve.PointAtStart.DistanceTo(end) < curve.PointAtStart.DistanceTo(start);
            RhinoHost.PointsClose(reversed ? end : start, curve.PointAtStart, tolerance);
            RhinoHost.PointsClose(reversed ? start : end, curve.PointAtEnd, tolerance);
            Curve expected = Assert.Single(limit.Values, candidate =>
                candidate.PointAtStart.DistanceTo(start) <= tolerance && candidate.PointAtEnd.DistanceTo(end) <= tolerance
                || candidate.PointAtStart.DistanceTo(end) <= tolerance && candidate.PointAtEnd.DistanceTo(start) <= tolerance);
            RhinoHost.PointsClose(expected.PointAtNormalizedLength(0.5d), curve.PointAtNormalizedLength(0.5d), tolerance);
            Assert.Equal(expected.GetLength(), curve.GetLength(), tolerance);
        });
    }

    [Fact]
    public async Task AnInteriorEdgeCannotSeedABoundaryEvenWhenItsIdExists() {
        SubDForm.Cuboid box = new(new Interval(0, 5), new Interval(-2, 1), new Interval(1, 9), (2, 3, 1));
        using SubD closed = await RhinoHost.RunAsync(box.Run(ModelGrid.Model, Plane.WorldYZ).Bind(static shapes => shapes.Only));
        uint interior = closed.Edges.First(static edge => edge.FaceCount == 2).Id;
        _ = await Expect.FailReasonAsync(SubDChain.Of(closed, new ChainSeed.Boundary(interior)), RhinoReason.Missing);
    }

    [Fact]
    public async Task AMixedMeshConversionReportsTheNonMeshBeforeAcquiringOptions() {
        using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 2, 2, 1);
        using LineCurve line = new(Point3d.Origin, new Point3d(1, 2, 3));
        SubDConversion.OfMeshes conversion = new() { Settings = Some<Func<SubDCreationOptions>>(
            static () => throw new InvalidOperationException(nameof(SubDCreationOptions))) };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(conversion.Run(ModelGrid.Model, [mesh, line]), RhinoReason.Mismatched);
        Assert.Equal(Some(1), fault.Index);
    }

    [Fact]
    public async Task ASubDSweepCannotSilentlyReplaceFrenetFramesWithFreeformFrames() {
        using ArcCurve path = new(new Arc(Plane.WorldXY, 8d, double.Pi));
        using LineCurve profile = new(path.PointAtStart, path.PointAtStart + Vector3d.ZAxis);
        SubDLoft.OnRail sweep = new(new Rail(path) { Alignment = new Alignment.Frenet() });
        _ = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [profile]), RhinoReason.Unsupported);
    }

#if !WINDOWS
    [Fact]
    public async Task AnOffCenterFanReplacesOnlyThePickedCapWithFourTriangles() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        uint top = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z == 8d).Id;
        Point3d center = new(1, 2, 8);
        SubDEdit.FanFace fan = new(top) { Center = Some(center) };
        using SubD split = await RhinoHost.RunAsync(RhinoHost.Bound(fan.Run(ModelGrid.Model, caps).Bind(static shapes => shapes.Only)));
        SubDFace bottom = Assert.Single(split.Faces, static face => face.EdgeCount == 4);
        RhinoHost.PointsClose(new Point3d(2.5, 1.5, 0), bottom.ControlNetCenterPoint, ModelGrid.Model.Absolute);
        Assert.Equal(4, split.Faces.Count(static face => face.EdgeCount == 3));
        SubDVertex hub = Assert.Single(split.Vertices, vertex => vertex.ControlNetPoint.DistanceTo(center) <= ModelGrid.Model.Absolute);
        Assert.Equal(4, split.Edges.Count(edge => edge.VertexFrom.Id == hub.Id || edge.VertexTo.Id == hub.Id));
        Assert.Equal((2, 8), (caps.Faces.Count, caps.Vertices.Count));
    }

    [Fact]
    public async Task SmoothingTheWholeCageRemovesEveryCreaseAndLeavesTheOriginalSharp() {
        SubDForm.Cuboid box = new(new Interval(0, 5), new Interval(0, 3), new Interval(0, 8), (1, 1, 1)) { Sharpness = SubDEdgeSharpness.CreaseValue };
        using SubD sharp = await RhinoHost.RunAsync(box.Run(ModelGrid.Model, Plane.WorldXY).Bind(static shapes => shapes.Only));
        SubDEdit.Tag smooth = new([], SubDEdgeTag.Smooth);
        using SubD rounded = await RhinoHost.RunAsync(RhinoHost.Bound(smooth.Run(ModelGrid.Model, sharp).Bind(static shapes => shapes.Only)));
        Assert.Equal(12, sharp.Edges.Count(static edge => edge.IsCrease));
        Assert.Equal(12, rounded.Edges.Count);
        Assert.DoesNotContain(rounded.Edges, static edge => edge.IsCrease);
        Assert.All(rounded.Vertices, static vertex => Assert.True(vertex.SurfacePoint().DistanceTo(vertex.ControlNetPoint) > ModelGrid.Model.Absolute));
    }
#endif

    [Fact]
    public async Task BridgingTwoEdgesOfOneBoundaryIsRepeatedAndLeavesItsFacesUntouched() {
        using SubD subd = Caps(new MeshFace(4, 5, 6, 7));
        uint[] bottomEdges = [.. subd.Edges.Where(static edge => AtHeight(edge, 0d)).Select(static edge => edge.Id)];

        SubDEdit.Bridge bridge = new(
            Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(subd, new ChainSeed.Boundary(bottomEdges[0])))),
            Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(subd, new ChainSeed.Boundary(bottomEdges[1])))));
        _ = await Expect.FailReasonAsync(bridge.Run(ModelGrid.Model, subd), RhinoReason.Repeated);
        Assert.Equal((2, 8), (subd.Faces.Count, subd.Edges.Count));
    }

    [Fact]
    public async Task ABridgeRefusalReportsBothIncompatibleLoopSizesInSelectionOrder() {
        using SubD subd = Caps(new MeshFace(4, 5, 6));
        uint bottomEdge = subd.Edges.First(static edge => AtHeight(edge, 0d)).Id;
        uint topEdge = subd.Edges.First(static edge => AtHeight(edge, 8d)).Id;

        SubDEdit.Bridge bridge = new(
            Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(subd, new ChainSeed.Boundary(bottomEdge)))),
            Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(subd, new ChainSeed.Boundary(topEdge)))));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(bridge.Run(ModelGrid.Model, subd), RhinoReason.Mismatched);
        Assert.Equal((4, 3), Assert.IsType<(int, int)>(fault.Subject));
        Assert.Equal((2, 7), (subd.Faces.Count, subd.Edges.Count));
    }

    [Fact]
    public async Task BridgingOppositelyOrientedLoopsPairsCorrespondingCornersAndClosesTheSubD() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        uint bottomEdge = caps.Edges.Single(static edge => AtHeight(edge, 0d) && edge.VertexFrom.ControlNetPoint.Y is 0d && edge.VertexTo.ControlNetPoint.Y is 0d).Id;
        uint topEdge = caps.Edges.Single(static edge => AtHeight(edge, 8d) && edge.VertexFrom.ControlNetPoint.Y is 0d && edge.VertexTo.ControlNetPoint.Y is 0d).Id;

        SubDEdit.Bridge bridge = new(
            Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(caps, new ChainSeed.Boundary(bottomEdge)))),
            Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(caps, new ChainSeed.Boundary(topEdge)))));
        using SubD bridged = await RhinoHost.RunAsync(bridge.Run(ModelGrid.Model, caps).Bind(static made => made.Only));

        Assert.True(bridged.IsValidWithLog(out string log), log);
        Assert.True(bridged.IsSolid);
        Assert.Equal((8, 12, 6), (bridged.Vertices.Count, bridged.Edges.Count, bridged.Faces.Count));
        SubDEdge[] connecting = [.. bridged.Edges.Where(static edge => edge.VertexFrom.ControlNetPoint.Z != edge.VertexTo.ControlNetPoint.Z)];
        Assert.Equal(4, connecting.Length);
        Assert.All(connecting, static edge => {
            Point3d from = edge.VertexFrom.ControlNetPoint;
            Point3d to = edge.VertexTo.ControlNetPoint;
            Assert.Equal((from.X, from.Y), (to.X, to.Y));
        });
        Assert.All(bridged.Edges, static edge => Assert.Equal(2, edge.FaceCount));
        Assert.Equal((8, 2, false), (caps.Edges.Count, caps.Faces.Count, caps.IsSolid));
    }

    private static bool AtHeight(SubDEdge edge, double z) => edge.VertexFrom.ControlNetPoint.Z == z && edge.VertexTo.ControlNetPoint.Z == z;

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
