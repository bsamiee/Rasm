using System.Collections.Generic;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Drawings;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rhino;
using Rhino.Geometry.MeshRefinements;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

public sealed class MeshTests {
    [Fact]
    public void PointGroupContainsExactlyItsDistinctOrthogonalSymmetriesAndIsClosed()
        => Assert.All(Seq<(PointGroup Group, int Order, int Reflections, bool Inversion)>(
            (PointGroup.T, 12, 0, false),
            (PointGroup.Td, 24, 12, false),
            (PointGroup.Th, 24, 12, true),
            (PointGroup.O, 24, 0, false),
            (PointGroup.Oh, 48, 24, true),
            (PointGroup.I, 60, 0, false),
            (PointGroup.Ih, 120, 60, true)),
            static row => {
                Seq<Transform> elements = row.Group.Elements;

                Assert.Equal(row.Order, elements.Count);
                Assert.Equal(row.Reflections, elements.Count(static element => element.Determinant < 0d));
                Assert.Single(elements, static element => Close(element, Transform.Identity));
                Assert.Equal(row.Inversion, elements.Exists(static element => Close(element, Transform.Scale(Point3d.Origin, -1d))));
                Assert.All(elements, element => {
                    Assert.InRange((element * Point3d.Origin).DistanceTo(Point3d.Origin), 0d, RhinoMath.SqrtEpsilon);
                    Vector3d x = element * Vector3d.XAxis;
                    Vector3d y = element * Vector3d.YAxis;
                    Vector3d z = element * Vector3d.ZAxis;
                    Assert.All(Seq(x.Length, y.Length, z.Length, Math.Abs(element.Determinant)), static length => Assert.Equal(1d, length, RhinoMath.SqrtEpsilon));
                    Assert.All(Seq(x * y, y * z, z * x), static dot => Assert.Equal(0d, dot, RhinoMath.SqrtEpsilon));
                    Assert.All(elements, other => {
                        Transform product = element * other;
                        Assert.Single(elements, candidate => Close(candidate, product));
                    });
                });
            });

    [Fact]
    public async Task OctahedralAxisOrbitHasSixVerticesEightFacesAndAnalyticVolume() {
        using HullMesh hull = await RhinoHost.RunAsync(new ConvexHull { Quick = true }.Run(ModelGrid.Model, PointGroup.O.Orbit(ModelGrid.Model, [new Point3d(3, 0, 0)])));
        Mesh solid = hull.Mesh;
        Point3d[] expected = [new(-3, 0, 0), new(3, 0, 0), new(0, -3, 0), new(0, 3, 0), new(0, 0, -3), new(0, 0, 3)];
        Assert.Equal(6, hull.Points.Count);
        Assert.All(expected, point => Assert.Single(hull.Points, candidate => candidate.DistanceTo(point) <= ModelGrid.Model.Absolute));
        Assert.Equal(8, hull.Facets.Count);
        Assert.All(hull.Facets, static facet => Assert.Equal(3, facet.Count));
        Assert.True(solid.IsValidWithLog(out string log), log);
        Assert.True(solid.IsClosed);
        Assert.Equal(2, solid.TopologyVertices.Count - solid.TopologyEdges.Count + solid.Faces.Count);
        Assert.Equal(36d, Math.Abs(solid.Volume()), 72d * ModelGrid.Model.Absolute);
    }

    [Fact]
    public Task CubePolesAreTranslatedDualOctahedronWithReciprocalRadius()
        => ModelGrid.Size.Select(ModelGrid.Point, Gen.Bool).SampleAsync(static async (radius, centre, split) => {
            using HullMesh whole = await CubeHullAsync(radius, centre);
            using HullMesh? triangles = split
                ? await RhinoHost.RunAsync(HullMesh.Validated(
                    whole.Points, whole.Facets.Bind(static facet => Seq(Seq(facet[0], facet[1], facet[2]), Seq(facet[0], facet[2], facet[3])))))
                : null;
            Seq<Point3d> poles = (triangles ?? whole).Poles(ModelGrid.Model, centre).ThrowIfFail();
            Point3d[] expected = [
                centre - Vector3d.XAxis / radius, centre + Vector3d.XAxis / radius,
                centre - Vector3d.YAxis / radius, centre + Vector3d.YAxis / radius,
                centre - Vector3d.ZAxis / radius, centre + Vector3d.ZAxis / radius,
            ];
            Assert.Equal(6, poles.Count);
            Assert.All(expected, point => Assert.Single(poles, pole => pole.DistanceTo(point) <= RhinoMath.SqrtEpsilon));
        });

    [Theory]
    [InlineData(-1d)]
    [InlineData(0d)]
    [InlineData(0.5)]
    [InlineData(1d)]
    public async Task PolarPlaneDistanceAtOrBelowToleranceIsRefused(double factor) {
        double tolerance = ModelGrid.Model.Absolute;
        using HullMesh cube = await CubeHullAsync(4d * tolerance, new Point3d(-4d * tolerance, 0, 0));
        Point3d centre = new(-factor * tolerance, 0, 0);
        Fault<RhinoReason> fault = cube.Poles(ModelGrid.Model, centre).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
    }

    [Fact]
    public async Task CollinearFacetCannotDefineAPolarPlane() {
        using HullMesh hull = await RhinoHost.RunAsync(HullMesh.Validated([new(0, 0, 0), new(2, 0, 0), new(6, 0, 0)], [Seq(0, 1, 2)]));
        Fault<RhinoReason> fault = hull.Poles(ModelGrid.Model, Point3d.Origin).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Invalid), Some(0)), (fault.Reason, fault.Index));
    }

    [Theory]
    [InlineData(-1)]
    [InlineData(3)]
    public async Task HullRejectsFacetNamingAVertexOutsidePointTable(int index) {
        Fault<RhinoReason> fault = (await HullMesh.Validated([new(0, 0, 0), new(2, 0, 0), new(0, 3, 0)], [Seq(0, 1, 2), Seq(0, 1, index)]).RequireFailureAsync())
            .Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
    }

    [Fact]
    public async Task OpenPatchOutlineIsInvalidEvenWithNoHoles() {
        using PolylineCurve outline = new([new Point3d(0, 0, 0), new Point3d(4, 0, 0), new Point3d(4, 3, 0), new Point3d(0, 3, 0)]);
        Assert.Equal(Some(RhinoReason.Invalid), (await new MeshPatch.Filled().Run(ModelGrid.Model, [outline]).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public async Task ClosedOutlineRejectsTheOpenHoleAtItsOwnIndex() {
        using PolylineCurve closed = new([new Point3d(1, 1, 0), new Point3d(2, 1, 0), new Point3d(2, 2, 0), new Point3d(1, 1, 0)]);
        using LineCurve open = new(new Point3d(3, 1, 0), new Point3d(4, 1, 0));
        using PolylineCurve outline = new([new Point3d(0, 0, 0), new Point3d(6, 0, 0), new Point3d(6, 4, 0), new Point3d(0, 4, 0), new Point3d(0, 0, 0)]);
        Fault<RhinoReason> fault = (await new MeshPatch.Filled { Holes = [closed, open] }.Run(ModelGrid.Model, [outline]).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Invalid), Some(1)), (fault.Reason, fault.Index));
        using Shapes<Mesh> patched = await RhinoHost.RunAsync(new MeshPatch.Filled { Holes = [closed] }.Run(ModelGrid.Model, [outline]));
    }

    [Theory]
    [InlineData(ComponentIndexType.MeshFace, 0)]
    [InlineData(ComponentIndexType.MeshTopologyEdge, 1)]
    public async Task FacePatchRefusesComponentsThatAreNotVertices(ComponentIndexType kind, int index) {
        using Mesh sheet = Sheet();
        FacePatch patch = new FacePatch.ThreeVertices(new(ComponentIndexType.MeshVertex, 0), new(kind, index), new(ComponentIndexType.MeshVertex, 3));
        Fault<RhinoReason> fault = (await new MeshEdit.Patch(patch).Stepped(ModelGrid.Model).Run(sheet).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Mismatched), Some(1)), (fault.Reason, fault.Index));
    }

    [Theory]
    [InlineData(-1)]
    [InlineData(4)]
    public async Task FacePatchRefusesAnOutOfRangeVertex(int index) {
        using Mesh sheet = Sheet();
        FacePatch patch = new FacePatch.ThreeVertices(new(ComponentIndexType.MeshVertex, 0), new(ComponentIndexType.MeshVertex, 2), new(ComponentIndexType.MeshVertex, index));
        Fault<RhinoReason> fault = (await new MeshEdit.Patch(patch).Stepped(ModelGrid.Model).Run(sheet).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(2)), (fault.Reason, fault.Index));
    }

    [Fact]
    public async Task ThreeVertexPatchClosesTheOneMissingTetrahedralFace() {
        using Mesh open = WithFaces([new(0, 0, 0), new(4, 0, 0), new(0, 3, 0), new(0, 0, 2)], [new(0, 2, 1), new(0, 1, 3), new(2, 0, 3)]);
        FacePatch patch = new FacePatch.ThreeVertices(new(ComponentIndexType.MeshVertex, 1), new(ComponentIndexType.MeshVertex, 2), new(ComponentIndexType.MeshVertex, 3));
        using Mesh closed = await RhinoHost.RunAsync(new MeshEdit.Patch(patch).Run(ModelGrid.Model, open).Bind(static made => made.Only));
        Assert.True(closed.IsValidWithLog(out string log), log);
        Assert.True(closed.IsClosed);
        Assert.Equal(4, closed.Faces.Count);
        Assert.Equal(4d, Math.Abs(closed.Volume()), 32d * ModelGrid.Model.Absolute);
        Assert.Equal(3, open.Faces.Count);
    }

    [Fact]
    public async Task ThreeFacesIncidentOnTheSameEdgeAreNonManifold() {
        using Mesh mesh = WithFaces([new(0, 0, 0), new(3, 0, 0), new(0, 2, 0), new(0, -2, 0), new(0, 0, 4)], [new(0, 1, 2), new(1, 0, 3), new(0, 1, 4)]);
        Assert.IsType<MeshManifold.NonManifold>(await RhinoHost.RunAsync(MeshManifold.Of(mesh)));
    }

    [Theory]
    [InlineData(false, true)]
    [InlineData(true, false)]
    public async Task ConsistentlyWoundTetrahedronIsSolidWithItsActualOrientation(bool inward, bool outward) {
        MeshFace[] faces = [new(0, 2, 1), new(0, 1, 3), new(1, 2, 3), new(2, 0, 3)];
        using Mesh mesh = WithFaces([new(0, 0, 0), new(4, 0, 0), new(0, 3, 0), new(0, 0, 2)],
            faces.Select(face => inward ? new MeshFace(face.A, face.C, face.B) : face));
        Assert.Equal(new MeshManifold.Solid(outward), await RhinoHost.RunAsync(MeshManifold.Of(mesh)));
    }

    [Fact]
    public async Task TetrahedronWithOneReversedFaceIsClosedButNotASolid() {
        using Mesh mesh = WithFaces([new(0, 0, 0), new(4, 0, 0), new(0, 3, 0), new(0, 0, 2)], [new(0, 1, 2), new(0, 1, 3), new(1, 2, 3), new(2, 0, 3)]);
        Assert.IsType<MeshManifold.Closed>(await RhinoHost.RunAsync(MeshManifold.Of(mesh)));
    }

    [Fact]
    public async Task DisjointSplitReturnsBothComponentsWithoutRepositioningThem() {
        using Mesh joined = Sheet();
        using Mesh other = WithFaces([new(10, 0, 0), new(12, 0, 0), new(10, 3, 0)], [new(0, 1, 2)]);
        joined.Append(other);
        using MeshPieces pieces = await RhinoHost.RunAsync(new MeshCut.Disjoint().Run(ModelGrid.Model, joined));
        Assert.Equal(2, pieces.Values.Count);
        Assert.Equal([0d, 10d], pieces.Values.Map(static mesh => mesh.GetBoundingBox(accurate: true).Min.X).Order());
        Assert.Equal([3d, 12d], pieces.Values.Map(static mesh => {
            using AreaMassProperties? area = AreaMassProperties.Compute(mesh);
            return Assert.IsType<AreaMassProperties>(area).Area;
        }).Order());
    }

    [Fact]
    public async Task QuadRemeshOfTwoDisconnectedBlocksRetainsBothPlanarRegions() {
        using Mesh first = Sheet();
        using Mesh second = WithFaces([new(10, 0, 0), new(13, 0, 0), new(13, 2, 0), new(10, 2, 0)], [new(0, 1, 2, 3)]);
        using Shapes<Mesh> made = await RhinoHost.RunAsync(new Remesh.Quads(new QuadRemeshParameters { TargetEdgeLength = 0.5d, DetectHardEdges = true })
            .Run(ModelGrid.Model, [first, second]));
        Mesh remeshed = made.Values[0];
        Assert.True(remeshed.IsValidWithLog(out string log), log);
        Assert.Equal(remeshed.Faces.Count, remeshed.Faces.QuadCount);
        Assert.Equal(2, remeshed.TopologyVertices.Count - remeshed.TopologyEdges.Count + remeshed.Faces.Count);
        using AreaMassProperties? area = AreaMassProperties.Compute(remeshed);
        Assert.Equal(18d, Assert.IsType<AreaMassProperties>(area).Area, 0.125d * (14d + 10d));
        Assert.InRange(remeshed.GetBoundingBox(accurate: true).Min.X, -0.5d, 0.5d);
        Assert.InRange(remeshed.GetBoundingBox(accurate: true).Max.X, 12.5d, 13.5d);
        Assert.Equal(0d, remeshed.GetBoundingBox(accurate: true).Min.Z);
        Assert.Equal(0d, remeshed.GetBoundingBox(accurate: true).Max.Z);
    }

    [Fact]
    public async Task ExtrudingOneQuadMovesItsFaceAndReportsTheNewSideWalls() {
        using Mesh sheet = Sheet();
        using WalledMeshes walled = await RhinoHost.RunAsync(new MeshThickening.Extruded([new(ComponentIndexType.MeshFace, 0)], Transform.Translation(0, 0, 5)) {
            KeepOriginalFaces = true,
            FaceDirection = MeshExtruderFaceDirectionMode.OrientClosedFrontOut,
        }.Run(ModelGrid.Model, sheet));
        Mesh prism = walled.Values[0];
        Assert.True(prism.IsValidWithLog(out string log), log);
        Assert.True(prism.IsClosed);
        Assert.Equal(60d, Math.Abs(prism.Volume()), 94d * ModelGrid.Model.Absolute);
        Assert.Equal(4, walled.Walls.Distinct().Count);
        Assert.All(walled.Walls, wall => Assert.Equal(2.5d, prism.Faces.GetFaceCenter(wall).Z, ModelGrid.Model.Absolute));
        Assert.Contains(walled.Moved, component => component.ComponentIndexType is ComponentIndexType.MeshFace
            && Math.Abs(prism.Faces.GetFaceCenter(component.Index).Z - 5d) <= ModelGrid.Model.Absolute);
        Assert.Equal(0d, sheet.GetBoundingBox(accurate: true).Max.Z);
    }

    [Fact]
    public Task IterativeFaceSelectionContinuesAwayFromThePreviousPickUntilTheBoundary()
        => Gen.Int[5, 12].Select(Gen.Int[5, 12], Gen.Bool, Gen.Bool).SampleAsync(static async (width, height, across, forward) => {
            using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, width), new Interval(0, height), width, height);
            Vector3d step = (forward ? 1d : -1d) * (across ? Vector3d.XAxis : Vector3d.YAxis);
            Point3d center = new(width / 2 + 0.5, height / 2 + 0.5, 0);
            int[] faces = [.. Enumerable.Range(0, mesh.Faces.Count)];
            int start = faces.Single(face => mesh.Faces.GetFaceCenter(face) == center - step);
            int selected = faces.Single(face => mesh.Faces.GetFaceCenter(face) == center);
            Seq<int> extension = await RhinoHost.RunAsync(new MeshSelection.FaceLoop(selected, [start]) { Iterative = true }.Extended(mesh));
            Point3d[] expected = [.. faces.Select(mesh.Faces.GetFaceCenter)
                .Where(point => (point - center) * step > 0d && Vector3d.CrossProduct(point - center, step).IsZero)
                .OrderBy(point => point.DistanceTo(center))];
            Assert.Equal(expected, extension.Select(mesh.Faces.GetFaceCenter));
        }, iter: 24);

    [Fact]
    public async Task AJoinedMeshBorderNamesEveryBoundaryEdgeAndExcludesTheInternalSeam() {
        using Mesh strip = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 3), 2, 1);
        EdgeCurves border = new(new EdgeFilter.Valence(EdgeAdjacency.Naked)) { Join = Some(new CurveCombination.Joined()) };
        using Shapes<Curve> result = await RhinoHost.RunAsync(border.Run(ModelGrid.Model, strip));
        Curve outline = Assert.Single(result.Values);
        Assert.True(outline.IsClosed);
        Assert.Equal(22d, outline.GetLength(), ModelGrid.Model.Absolute);
        Assert.Equal(Enumerable.Range(0, strip.TopologyEdges.Count).Where(index => strip.TopologyEdges.EdgeLine(index).PointAt(0.5).X != 4d),
            Assert.Single(result.Sources).Order());
    }

    [Fact]
    public Task AnElevatedBoxProjectsToItsFootprintInTheRequestedPlane()
        => Gen.Int[2, 12].Select(Gen.Int[3, 14], Gen.Int[1, 9]).SampleAsync(static async (depth, height, gap) => {
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(gap, 0, 0, gap + 2, depth, height), 2, 2, 2);
            using Shapes<PolylineCurve> result = await RhinoHost.RunAsync(new MeshOutlines(Plane.WorldYZ).Run(ModelGrid.Model, mesh));
            PolylineCurve outline = Assert.Single(result.Values);
            Assert.True(outline.IsClosed);
            using AreaMassProperties area = AreaMassProperties.Compute(outline);
            Assert.Equal(depth * height, area.Area, 2d * (depth + height) * ModelGrid.Model.Absolute);
            Assert.InRange(area.Centroid.DistanceTo(new Point3d(0, depth / 2d, height / 2d)), 0d, ModelGrid.Model.Absolute);
        }, iter: 16);

    [Fact]
    public async Task TakingTheExtractedMeshReleasesOnlyTheRemainder() {
        using Mesh grid = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 6), new Interval(0, 4), 3, 1);
        MeshPieces pieces = await RhinoHost.RunAsync(new MeshCut.Extracted(new MeshExtraction.Faces([1])).Run(ModelGrid.Model, grid));
        Mesh remainder = Assert.Single(pieces.Remaining.ToSeq());
        using Mesh taken = await RhinoHost.RunAsync(pieces.Only);
        Assert.True(remainder.Disposed);
        Assert.Equal(new Point3d(3, 2, 0), taken.Faces.GetFaceCenter(0));
        Assert.Single(taken.Faces);
        Assert.Equal(3, grid.Faces.Count);
    }

    [Theory]
    [InlineData(1, true)]
    [InlineData(2, true)]
    [InlineData(1, false)]
    [InlineData(2, false)]
    public async Task FixedBoundaryRefinementPreservesTheEntirePerimeterAtEveryLevel(int level, bool triangle) {
        using Mesh input = triangle ? WithFaces([new(0, 0, 0), new(4, 0, 0), new(0, 3, 0)], [new(0, 1, 2)]) : Sheet();
        Refinement scheme = triangle ? new Refinement.Loop(LoopFormula.Loop) : new Refinement.CatmullClark();
        using Mesh refined = await RhinoHost.RunAsync(new MeshEdit.Refine(scheme, level) { NakedEdges = CreaseEdges.NakedFixed }
            .Run(ModelGrid.Model, input).Bind(static made => made.Only));
        Polyline boundary = Assert.Single(refined.GetNakedEdges());
        Assert.Equal(triangle ? 12d : 14d, boundary.Length, ModelGrid.Model.Absolute);
        Assert.All(input.Vertices.ToPoint3dArray(), point => Assert.Contains(point, boundary));
        Assert.Equal(1 << (2 * level), triangle ? refined.Faces.TriangleCount : refined.Faces.QuadCount);
        Assert.Equal(1, refined.TopologyVertices.Count - refined.TopologyEdges.Count + refined.Faces.Count);
    }

    private static bool Close(Transform first, Transform second)
        => (first * Vector3d.XAxis - second * Vector3d.XAxis).Length <= RhinoMath.SqrtEpsilon
        && (first * Vector3d.YAxis - second * Vector3d.YAxis).Length <= RhinoMath.SqrtEpsilon
        && (first * Vector3d.ZAxis - second * Vector3d.ZAxis).Length <= RhinoMath.SqrtEpsilon;

    private static Task<HullMesh> CubeHullAsync(double radius, Point3d centre)
        => RhinoHost.RunAsync(HullMesh.Validated(
            Seq(
                new Point3d(-radius, -radius, -radius), new Point3d(radius, -radius, -radius),
                new Point3d(radius, radius, -radius), new Point3d(-radius, radius, -radius),
                new Point3d(-radius, -radius, radius), new Point3d(radius, -radius, radius),
                new Point3d(radius, radius, radius), new Point3d(-radius, radius, radius)
            ).Map(point => point + new Vector3d(centre)),
            [Seq(0, 3, 7, 4), Seq(1, 5, 6, 2), Seq(0, 4, 5, 1), Seq(3, 2, 6, 7), Seq(0, 1, 2, 3), Seq(4, 7, 6, 5)]));

    private static Mesh Sheet() => WithFaces([new(0, 0, 0), new(4, 0, 0), new(4, 3, 0), new(0, 3, 0)], [new(0, 1, 2, 3)]);

    private static Mesh WithFaces(Point3d[] vertices, IEnumerable<MeshFace> faces) {
        Mesh mesh = new();
        mesh.Vertices.AddVertices(vertices);
        mesh.Faces.AddFaces(faces);
        return mesh;
    }
}
