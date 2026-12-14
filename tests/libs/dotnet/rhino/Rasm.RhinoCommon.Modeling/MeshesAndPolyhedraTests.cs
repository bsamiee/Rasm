using System.Collections.Generic;
using CsCheck;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rhino;
using Rhino.Geometry.MeshRefinements;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MeshesAndPolyhedraTests {

    // --- [GROUPS]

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
                Assert.Single(elements.Where(static element => Close(element, Transform.Identity)));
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
                        Assert.Single(elements.Where(candidate => Close(candidate, product)));
                    });
                });
            });

    [Fact]
    public async Task OctahedralAxisOrbitHasSixVerticesEightFacesAndAnalyticVolume() {
        (Mesh mesh, Hull hull) = await RhinoHost.RunAsync(Polyhedra.Orbit(ModelGrid.Model, PointGroup.O, [new Point3d(3, 0, 0)]));
        using Mesh solid = mesh;
        Point3d[] expected = [new(-3, 0, 0), new(3, 0, 0), new(0, -3, 0), new(0, 3, 0), new(0, 0, -3), new(0, 0, 3)];
        Assert.Equal(6, hull.Points.Count);
        Assert.All(expected, point => Assert.Single(hull.Points.Where(candidate => candidate.DistanceTo(point) <= ModelGrid.Model.Absolute)));
        Assert.Equal(8, hull.Facets.Count);
        Assert.All(hull.Facets, static facet => Assert.Equal(3, facet.Count));
        Assert.True(solid.IsValidWithLog(out string log), log);
        Assert.True(solid.IsClosed);
        Assert.Equal(2, solid.TopologyVertices.Count - solid.TopologyEdges.Count + solid.Faces.Count);
        Assert.Equal(36d, Math.Abs(solid.Volume()), 72d * ModelGrid.Model.Absolute);
    }

    // --- [POLAR]

    [Fact]
    public void CubePolesAreTranslatedDualOctahedronWithReciprocalRadius()
        => ModelGrid.Size.Select(ModelGrid.Point, Gen.Bool).Sample(static (radius, centre, split) => {
            Hull whole = CubeHull(radius, centre);
            Hull cube = split ? Hull.Validated(whole.Points, whole.Facets.Bind(static facet => Seq(Seq(facet[0], facet[1], facet[2]), Seq(facet[0], facet[2], facet[3])))).ThrowIfFail() : whole;
            Seq<Point3d> poles = cube.Poles(centre, ModelGrid.Model.Absolute).ThrowIfFail();
            Point3d[] expected = [
                centre - Vector3d.XAxis / radius, centre + Vector3d.XAxis / radius,
                centre - Vector3d.YAxis / radius, centre + Vector3d.YAxis / radius,
                centre - Vector3d.ZAxis / radius, centre + Vector3d.ZAxis / radius,
            ];
            Assert.Equal(6, poles.Count);
            Assert.All(expected, point => Assert.Single(poles.Where(pole => pole.DistanceTo(point) <= RhinoMath.SqrtEpsilon)));
        });

    [Theory]
    [InlineData(-1d)]
    [InlineData(0d)]
    [InlineData(0.5)]
    [InlineData(1d)]
    public void PolarPlaneDistanceAtOrBelowToleranceIsRefused(double factor) {
        double tolerance = ModelGrid.Model.Absolute;
        Hull cube = CubeHull(4d * tolerance, new Point3d(-4d * tolerance, 0, 0));
        Point3d centre = new(-factor * tolerance, 0, 0);
        Fault<RhinoReason> fault = cube.Poles(centre, tolerance).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
    }

    [Fact]
    public void PolarPlaneDistanceAboveTolerancePermitsTheReciprocal() {
        double tolerance = ModelGrid.Model.Absolute;
        Hull cube = CubeHull(4d * tolerance, new Point3d(-4d * tolerance, 0, 0));
        Point3d centre = new(-2d * tolerance, 0, 0);
        Seq<Point3d> poles = cube.Poles(centre, tolerance).ThrowIfFail();
        Point3d expected = centre + Vector3d.XAxis / (2d * tolerance);
        Assert.Single(poles.Where(pole => pole.DistanceTo(expected) <= RhinoMath.SqrtEpsilon));
    }

    [Fact]
    public async Task PolarHullOfTranslatedCubeIsTheReciprocalOctahedron() {
        Point3d centre = new(3, 4, 5);
        (Mesh mesh, Hull hull) = await RhinoHost.RunAsync(Polyhedra.Polar(ModelGrid.Model, CubeHull(2d, centre), centre));
        using Mesh dual = mesh;
        Assert.True(dual.IsValidWithLog(out string log), log);
        Assert.True(dual.IsClosed);
        Assert.Equal((6, 8), (hull.Points.Count, hull.Facets.Count));
        Assert.Equal(1d / 6d, Math.Abs(dual.Volume()), 2d * ModelGrid.Model.Absolute);
        Assert.All(hull.Points, point => Assert.Equal(0.5d, point.DistanceTo(centre), ModelGrid.Model.Absolute));
    }

    [Fact]
    public void CollinearFacetCannotDefineAPolarPlane() {
        Hull hull = Hull.Validated([new(0, 0, 0), new(2, 0, 0), new(6, 0, 0)], [Seq(0, 1, 2)]).ThrowIfFail();
        Fault<RhinoReason> fault = hull.Poles(Point3d.Origin, ModelGrid.Model.Absolute).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Invalid), Some(0)), (fault.Reason, fault.Index));
    }

    [Theory]
    [InlineData(-1)]
    [InlineData(3)]
    public void HullRejectsFacetNamingAVertexOutsidePointTable(int index)
        => Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)),
            Hull.Validated([new(0, 0, 0), new(2, 0, 0), new(0, 3, 0)], [Seq(0, 1, 2), Seq(0, 1, index)]).RequireFailure().Single<Fault<RhinoReason>>() switch {
                var fault => (fault.Reason, fault.Index),
            });

    // --- [PATCHES]

    [Fact]
    public void OpenPatchOutlineIsInvalidEvenWithNoHoles() {
        PatchOuter outline = new PatchOuter.Outline([new(0, 0, 0), new(4, 0, 0), new(4, 3, 0), new(0, 3, 0)], None);
        Assert.Equal(Some(RhinoReason.Invalid), PatchBoundary.Validated(outline, []).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public void ClosedOutlineRejectsTheOpenHoleAtItsOwnIndex() {
        using PolylineCurve closed = new([new Point3d(1, 1, 0), new Point3d(2, 1, 0), new Point3d(2, 2, 0), new Point3d(1, 1, 0)]);
        using LineCurve open = new(new Point3d(3, 1, 0), new Point3d(4, 1, 0));
        PatchOuter outline = new PatchOuter.Outline([new(0, 0, 0), new(6, 0, 0), new(6, 4, 0), new(0, 4, 0), new(0, 0, 0)], None);
        Fault<RhinoReason> fault = PatchBoundary.Validated(outline, [closed, open]).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Invalid), Some(1)), (fault.Reason, fault.Index));
        Assert.True(PatchBoundary.Validated(outline, [closed]).IsSucc);
    }

    [Theory]
    [InlineData(ComponentIndexType.MeshFace, 0)]
    [InlineData(ComponentIndexType.MeshTopologyEdge, 1)]
    public async Task FacePatchRefusesComponentsThatAreNotVertices(ComponentIndexType kind, int index) {
        using Mesh sheet = Sheet();
        FacePatch patch = new FacePatch.ThreeVertices(new(ComponentIndexType.MeshVertex, 0), new(kind, index), new(ComponentIndexType.MeshVertex, 3));
        Fault<RhinoReason> fault = (await patch.Patch.Run(sheet).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Mismatched), Some(1)), (fault.Reason, fault.Index));
    }

    [Theory]
    [InlineData(-1)]
    [InlineData(4)]
    public async Task FacePatchRefusesAnOutOfRangeVertex(int index) {
        using Mesh sheet = Sheet();
        FacePatch patch = new FacePatch.ThreeVertices(new(ComponentIndexType.MeshVertex, 0), new(ComponentIndexType.MeshVertex, 2), new(ComponentIndexType.MeshVertex, index));
        Fault<RhinoReason> fault = (await patch.Patch.Run(sheet).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(2)), (fault.Reason, fault.Index));
    }

    [Fact]
    public async Task ThreeVertexPatchClosesTheOneMissingTetrahedralFace() {
        using Mesh open = WithFaces([new(0, 0, 0), new(4, 0, 0), new(0, 3, 0), new(0, 0, 2)], [new(0, 2, 1), new(0, 1, 3), new(2, 0, 3)]);
        FacePatch patch = new FacePatch.ThreeVertices(new(ComponentIndexType.MeshVertex, 1), new(ComponentIndexType.MeshVertex, 2), new(ComponentIndexType.MeshVertex, 3));
        using Mesh closed = await RhinoHost.RunAsync(Edits.Apply(Stage.Geometry<Mesh>(), open, [patch.Patch]));
        Assert.True(closed.IsValidWithLog(out string log), log);
        Assert.True(closed.IsClosed);
        Assert.Equal(4, closed.Faces.Count);
        Assert.Equal(4d, Math.Abs(closed.Volume()), 32d * ModelGrid.Model.Absolute);
        Assert.Equal(3, open.Faces.Count);
    }

    // --- [MANIFOLDS]

    [Theory]
    [InlineData(false, true)]
    [InlineData(true, false)]
    public async Task TwoFacesWithOneSharedEdgeClassifyOpenAndPreserveOrientation(bool reversed, bool oriented) {
        using Mesh sheet = WithFaces([new(0, 0, 0), new(4, 0, 0), new(0, 3, 0), new(4, 3, 0)],
            [new(0, 1, 2), reversed ? new(1, 2, 3) : new(1, 3, 2)]);
        Assert.Equal(new MeshManifold.Open(oriented), await RhinoHost.RunAsync(MeshManifold.Of(sheet)));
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

    // --- [SPLITS_AND_CONSTRUCTION]

    [Fact]
    public async Task DisjointSplitOfAnUnsplitMeshReturnsNoPieces() {
        using Mesh sheet = Sheet();
        Assert.Empty((await RhinoHost.RunAsync(MeshTopology.Split(ModelGrid.Model, sheet, new MeshSplit.Disjoint(), None))).Meshes);
    }

    [Fact]
    public async Task DisjointSplitReturnsBothComponentsWithoutRepositioningThem() {
        using Mesh joined = Sheet();
        using Mesh other = WithFaces([new(10, 0, 0), new(12, 0, 0), new(10, 3, 0)], [new(0, 1, 2)]);
        joined.Append(other);
        (Seq<Mesh> pieces, _) = await RhinoHost.RunAsync(MeshTopology.Split(ModelGrid.Model, joined, new MeshSplit.Disjoint(), None));
        Assert.Equal(2, pieces.Count);
        Assert.Equal([0d, 10d], pieces.Map(static mesh => mesh.GetBoundingBox(accurate: true).Min.X).Order());
        Assert.Equal([3d, 12d], pieces.Map(static mesh => {
            using AreaMassProperties area = AreaMassProperties.Compute(mesh);
            return area.Area;
        }).Order());
        pieces.Iter(static mesh => mesh.Dispose());
    }

    [Fact]
    public async Task QuadRemeshOfTwoDisconnectedBlocksRetainsBothPlanarRegions() {
        using Mesh first = Sheet();
        using Mesh second = WithFaces([new(10, 0, 0), new(13, 0, 0), new(13, 2, 0), new(10, 2, 0)], [new(0, 1, 2, 3)]);
        using Mesh remeshed = await RhinoHost.RunAsync(MeshConstruction.QuadRemesh(
            Seq(first, second), new QuadRemeshParameters { TargetEdgeLength = 0.5d, DetectHardEdges = true }, [], None));
        Assert.True(remeshed.IsValidWithLog(out string log), log);
        Assert.Equal(remeshed.Faces.Count, remeshed.Faces.QuadCount);
        Assert.Equal(2, remeshed.TopologyVertices.Count - remeshed.TopologyEdges.Count + remeshed.Faces.Count);
        using AreaMassProperties area = AreaMassProperties.Compute(remeshed);
        Assert.Equal(18d, area.Area, 0.125d * (14d + 10d));
        Assert.InRange(remeshed.GetBoundingBox(accurate: true).Min.X, -0.5d, 0.5d);
        Assert.InRange(remeshed.GetBoundingBox(accurate: true).Max.X, 12.5d, 13.5d);
        Assert.Equal(0d, remeshed.GetBoundingBox(accurate: true).Min.Z);
        Assert.Equal(0d, remeshed.GetBoundingBox(accurate: true).Max.Z);
    }

    [Fact]
    public async Task ShrinkWrapWithOutwardOffsetYieldsAnEnclosingSolid() {
        const double EdgeLength = 0.5d;
        using Mesh box = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 6, 8, 10), 6, 8, 10);
        using Mesh wrapped = await RhinoHost.RunAsync(MeshConstruction.ShrinkWrap(box,
            new ShrinkWrapParameters { TargetEdgeLength = EdgeLength, Offset = 2d, SmoothingIterations = 0, PolygonOptimization = 0 }));
        Assert.True(wrapped.IsValidWithLog(out string log), log);
        Assert.True(wrapped.IsClosed);
        BoundingBox bounds = wrapped.GetBoundingBox(accurate: true);
        Assert.InRange(bounds.Min.X, -2d - EdgeLength, -2d + EdgeLength);
        Assert.InRange(bounds.Max.X, 8d - EdgeLength, 8d + EdgeLength);
        Assert.InRange(bounds.Min.Y, -2d - EdgeLength, -2d + EdgeLength);
        Assert.InRange(bounds.Max.Y, 10d - EdgeLength, 10d + EdgeLength);
        Assert.InRange(bounds.Min.Z, -2d - EdgeLength, -2d + EdgeLength);
        Assert.InRange(bounds.Max.Z, 12d - EdgeLength, 12d + EdgeLength);
        Assert.True(wrapped.IsPointInside(new Point3d(3, 4, 5), ModelGrid.Model.Absolute, strictlyIn: true));
    }

    [Fact]
    public async Task CatmullClarkRefinesAQuadIntoFourQuadsWithoutMovingItsFixedBoundary() {
        using Mesh sheet = Sheet();
        using Mesh refined = await RhinoHost.RunAsync(MeshConstruction.Refine(sheet, new Refinement.CatmullClark(), 1, CreaseEdges.NakedFixed));
        Assert.True(refined.IsValidWithLog(out string log), log);
        Assert.Equal((4, 4, 9), (refined.Faces.Count, refined.Faces.QuadCount, refined.TopologyVertices.Count));
        using AreaMassProperties area = AreaMassProperties.Compute(refined);
        Assert.Equal(12d, area.Area, 14d * ModelGrid.Model.Absolute);
        Assert.Equal(1, refined.TopologyVertices.Count - refined.TopologyEdges.Count + refined.Faces.Count);
        Assert.Single(sheet.Faces);
    }

    [Fact]
    public async Task LoopRefinementOfTriangleCreatesFourTrianglesWithoutMovingItsFixedBoundary() {
        using Mesh triangle = WithFaces([new(0, 0, 0), new(4, 0, 0), new(0, 3, 0)], [new(0, 1, 2)]);
        using Mesh refined = await RhinoHost.RunAsync(MeshConstruction.Refine(triangle, new Refinement.Loop(LoopFormula.Loop), 1, CreaseEdges.NakedFixed));
        Assert.True(refined.IsValidWithLog(out string log), log);
        Assert.Equal((4, 4, 6), (refined.Faces.Count, refined.Faces.TriangleCount, refined.TopologyVertices.Count));
        using AreaMassProperties area = AreaMassProperties.Compute(refined);
        Assert.Equal(6d, area.Area, 12d * ModelGrid.Model.Absolute);
        Assert.Equal(1, refined.TopologyVertices.Count - refined.TopologyEdges.Count + refined.Faces.Count);
        Assert.Single(triangle.Faces);
    }

    [Fact]
    public async Task SolidifyingDirectionalOffsetOfRectangleCreatesFourWallsAndAnalyticPrism() {
        using Mesh sheet = Sheet();
        (Mesh mesh, Seq<int> walls) = await RhinoHost.RunAsync(MeshConstruction.Offset(sheet, 2d, solidify: true, Some(Vector3d.ZAxis)));
        using Mesh prism = mesh;
        Assert.True(prism.IsValidWithLog(out string log), log);
        Assert.True(prism.IsClosed);
        Assert.Equal(24d, Math.Abs(prism.Volume()), 52d * ModelGrid.Model.Absolute);
        Assert.Equal(4, walls.Distinct().Count);
        Assert.All(walls, wall => {
            Assert.InRange(wall, 0, prism.Faces.Count - 1);
            Assert.InRange(prism.Faces.GetFaceCenter(wall).Z, 1d - ModelGrid.Model.Absolute, 1d + ModelGrid.Model.Absolute);
        });
        Assert.Equal(0d, sheet.GetBoundingBox(accurate: true).Max.Z);
    }

    [Fact]
    public async Task ExtrudingOneQuadMovesItsFaceAndReportsTheNewSideWalls() {
        using Mesh sheet = Sheet();
        (Mesh mesh, Seq<ComponentIndex> components, Seq<int> walls) = await RhinoHost.RunAsync(MeshConstruction.Extrude(sheet, [new(ComponentIndexType.MeshFace, 0)], static extruder => {
            extruder.KeepOriginalFaces = true;
            extruder.FaceDirectionMode = MeshExtruderFaceDirectionMode.OrientClosedFrontOut;
            extruder.Transform = Transform.Translation(0, 0, 5);
        }));
        using Mesh prism = mesh;
        Assert.True(prism.IsValidWithLog(out string log), log);
        Assert.True(prism.IsClosed);
        Assert.Equal(60d, Math.Abs(prism.Volume()), 94d * ModelGrid.Model.Absolute);
        Assert.Equal(4, walls.Distinct().Count);
        Assert.All(walls, wall => Assert.Equal(2.5d, prism.Faces.GetFaceCenter(wall).Z, ModelGrid.Model.Absolute));
        Assert.Contains(components, component => component.ComponentIndexType is ComponentIndexType.MeshFace
            && Math.Abs(prism.Faces.GetFaceCenter(component.Index).Z - 5d) <= ModelGrid.Model.Absolute);
        Assert.Equal(0d, sheet.GetBoundingBox(accurate: true).Max.Z);
    }

    // --- [GEOMETRY]

    private static bool Close(Transform first, Transform second)
        => (first * Vector3d.XAxis - second * Vector3d.XAxis).Length <= RhinoMath.SqrtEpsilon
        && (first * Vector3d.YAxis - second * Vector3d.YAxis).Length <= RhinoMath.SqrtEpsilon
        && (first * Vector3d.ZAxis - second * Vector3d.ZAxis).Length <= RhinoMath.SqrtEpsilon;

    private static Hull CubeHull(double radius, Point3d centre)
        => Hull.Validated(
            Seq(
                new Point3d(-radius, -radius, -radius), new Point3d(radius, -radius, -radius),
                new Point3d(radius, radius, -radius), new Point3d(-radius, radius, -radius),
                new Point3d(-radius, -radius, radius), new Point3d(radius, -radius, radius),
                new Point3d(radius, radius, radius), new Point3d(-radius, radius, radius)
            ).Map(point => point + new Vector3d(centre)),
            [Seq(0, 3, 7, 4), Seq(1, 5, 6, 2), Seq(0, 4, 5, 1), Seq(3, 2, 6, 7), Seq(0, 1, 2, 3), Seq(4, 7, 6, 5)]).ThrowIfFail();

    private static Mesh Sheet() => WithFaces([new(0, 0, 0), new(4, 0, 0), new(4, 3, 0), new(0, 3, 0)], [new(0, 1, 2, 3)]);

    private static Mesh WithFaces(Point3d[] vertices, IEnumerable<MeshFace> faces) {
        Mesh mesh = new();
        mesh.Vertices.AddVertices(vertices);
        mesh.Faces.AddFaces(faces);
        return mesh;
    }
}
