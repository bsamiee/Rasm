using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.SubDs;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SectionsProximityShapesSubDsTests {

    // --- [SECTIONS]

    [Theory]
    [InlineData(2)]
    [InlineData(4)]
    public void MeshFieldRequiresOneScalarPerVertex(int count) {
        using Mesh mesh = FieldTriangle();
        Fault<RhinoReason> fault = MeshField.Validated(mesh, MeshVertexSpace.Vertex, toSeq(Enumerable.Repeat(1d, count))).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Mismatched, fault.Reason);
    }

    [Theory]
    [InlineData(double.NaN, 0)]
    [InlineData(double.PositiveInfinity, 1)]
    [InlineData(double.NegativeInfinity, 2)]
    public void MeshFieldReportsTheNonFiniteScalarAtItsVertex(double scalar, int vertex) {
        using Mesh mesh = FieldTriangle();
        Seq<double> values = toSeq(Enumerable.Range(0, 3).Select(index => index == vertex ? scalar : index));

        Fault<RhinoReason> fault = MeshField.Validated(mesh, MeshVertexSpace.Vertex, values).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(vertex)), (fault.Reason, fault.Index));
    }

    [Fact]
    public async Task LevelsOfATriangleCrossItsEdgesWhereTheFieldDoes() {
        using Mesh mesh = FieldTriangle();
        MeshField field = MeshField.Validated(mesh, MeshVertexSpace.Vertex, [0d, 4d, 8d]).ThrowIfFail();
        Point3d[] original = mesh.Vertices.ToPoint3dArray();

        Seq<(double Level, Seq<Curve> Curves)> sections = await RhinoHost.RunAsync(field.Levels(ModelGrid.Model, mesh, [6d, 2d]));

        Assert.Collection(sections,
            static section => AssertLevel(section, 6d, new Point3d(13.5, 24.5, 33.5), new Point3d(10.75, 26, 33.75)),
            static section => AssertLevel(section, 2d, new Point3d(13, 20.5, 31), new Point3d(10.25, 22, 31.25)));
        Assert.Equal(original, mesh.Vertices.ToPoint3dArray());
    }

    [Fact]
    public Task HeightLevelsOfAFoldedMeshAreItsHorizontalPlaneSections()
        => Gen.Int[1, 4].Select(Gen.Int[0, 7], Gen.Bool).SampleAsync(static async (divisions, eighth, welded) => {
            using Mesh? created = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 12, 6, 8), divisions, divisions, divisions);
            Mesh mesh = Assert.IsType<Mesh>(created);
            mesh.Vertices.CombineIdentical(ignoreNormals: welded, ignoreAdditional: welded);
            double level = eighth + 0.3;
            MeshField field = MeshField.Validated(mesh, MeshVertexSpace.Vertex, toSeq(mesh.Vertices.Select(static at => (double)at.Z))).ThrowIfFail();
            (_, Seq<Curve> curves) = Assert.Single(await RhinoHost.RunAsync(field.Levels(ModelGrid.Model, mesh, [level])));
            using Curve section = Assert.Single(curves);
            Assert.True(section.IsClosed);
            Assert.Equal(36d, section.GetLength(), ModelGrid.Model.Absolute);
            BoundingBox bounds = section.GetBoundingBox(accurate: true);
            Assert.InRange(bounds.Min.DistanceTo(new Point3d(0d, 0d, level)) + bounds.Max.DistanceTo(new Point3d(12d, 6d, level)), 0d, ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task TranslatedBoxCutsAtEachRequestedPlaneWithoutMovingTheSource() {
        using Brep? created = new Box(new BoundingBox(0, 0, 4, 8, 6, 14)).ToBrep();
        Brep box = Assert.IsType<Brep>(created);
        SectionSubject subject = new SectionSubject.Shape(box) { Xform = Transform.Translation(17, -9, 10) };
        Plane lowerPlane = new(new Point3d(0, 0, 17), Vector3d.ZAxis);
        Plane upperPlane = new(new Point3d(0, 0, 21), Vector3d.ZAxis);

        using SectionShapes sections = await RhinoHost.RunAsync(new Section(new FrameArray.Through([lowerPlane, upperPlane])).Run(ModelGrid.Model, subject));

        Assert.Collection(sections.Cuts, cut => AssertBoxSection(cut, lowerPlane), cut => AssertBoxSection(cut, upperPlane));
        BoundingBox bounds = box.GetBoundingBox(accurate: true);
        Assert.Equal((new Point3d(0, 0, 4), new Point3d(8, 6, 14)), (bounds.Min, bounds.Max));
    }

    [Fact]
    public async Task APlaneMissingTheBoxStillHasAnEmptySection() {
        using Brep box = new Box(new BoundingBox(0, 0, 4, 8, 6, 14)).ToBrep();
        Plane plane = new(new Point3d(0, 0, 17), Vector3d.ZAxis);

        using SectionShapes sections = await RhinoHost.RunAsync(new Section(new FrameArray.Through([plane])).Run(ModelGrid.Model, new SectionSubject.Shape(box)));
        (Plane cutPlane, Seq<Curve> curves, Seq<Point3d> points) = Assert.Single(sections.Cuts);

        Assert.Equal(plane, cutPlane);
        Assert.Empty(curves);
        Assert.Empty(points);
    }

    [Fact]
    public async Task CloudCannotBypassItsSectionSpecificSettings() {
        using PointCloud cloud = new([Point3d.Origin]);

        Error failure = await new Section(new FrameArray.Through([Plane.WorldXY])).Run(ModelGrid.Model, new SectionSubject.Shape(cloud)).RequireFailureAsync();
        Assert.Equal(RhinoReason.Mismatched, failure.Single<Fault<RhinoReason>>().Reason);
    }

    private static Mesh FieldTriangle() {
        Mesh mesh = new();
        mesh.Vertices.AddVertices([new Point3d(10, 20, 30), new Point3d(16, 21, 32), new Point3d(11, 28, 35)]);
        mesh.Faces.AddFace(0, 1, 2);
        return mesh;
    }

    private static void AssertLevel((double Level, Seq<Curve> Curves) section, double level, Point3d first, Point3d second) {
        using Curve curve = Assert.Single(section.Curves);

        Assert.Equal(level, section.Level);
        Assert.False(curve.IsClosed);
        Assert.Equal(first.DistanceTo(second), curve.GetLength(), ModelGrid.Model.Absolute);
        Assert.All(Seq(first, second), point =>
            Assert.InRange(Math.Min(curve.PointAtStart.DistanceTo(point), curve.PointAtEnd.DistanceTo(point)), 0d, ModelGrid.Model.Absolute));
    }

    private static void AssertBoxSection((Plane Plane, Seq<Curve> Curves, Seq<Point3d> Points) cut, Plane plane) {
        Curve curve = Assert.Single(cut.Curves);
        using AreaMassProperties? computed = AreaMassProperties.Compute(curve);
        AreaMassProperties area = Assert.IsType<AreaMassProperties>(computed);

        Assert.Equal(plane, cut.Plane);
        Assert.Empty(cut.Points);
        Assert.True(curve.IsClosed);
        Assert.Equal(48d, area.Area, 28d * ModelGrid.Model.Absolute);
        Assert.InRange(area.Centroid.DistanceTo(new Point3d(21, -6, plane.OriginZ)), 0d, ModelGrid.Model.Absolute);
        Assert.Equal(28d, curve.GetLength(), ModelGrid.Model.Absolute);
    }

    // --- [PROXIMITY]

    [Fact]
    public void LineNearestReturnsTheOrthogonalProjectionAndItsParameterUnderTranslation()
        => ModelGrid.Point.Select(ModelGrid.Size, ModelGrid.Fraction.Where(static fraction => fraction is >= 0.1 and <= 0.9), ModelGrid.Size)
            .Sample(static (origin, width, fraction, height) => {
                using LineCurve line = new(origin, origin + width * Vector3d.XAxis);
                Point3d projected = origin + fraction * width * Vector3d.XAxis;

                ClosestPoint closest = Assert.Single(Closest.Foot(line, projected + height * Vector3d.ZAxis, None).ThrowIfFail().ToSeq());

                Assert.InRange(closest.Point.DistanceTo(projected), 0d, ModelGrid.Model.Absolute);
                Assert.True(closest.Component.IsNone);
                Assert.InRange(line.PointAt(Assert.Single(closest.Parameters)).DistanceTo(projected), 0d, ModelGrid.Model.Absolute);
                Assert.InRange((Assert.Single(closest.Normal.ToSeq()) - Vector3d.XAxis).Length, 0d, ModelGrid.Model.Absolute);
            });

    [Fact]
    public void PointCloudSearchIncludesTheLimitItselfAndExcludesPointsJustBeyondIt()
        => ModelGrid.NearTolerance(ModelGrid.Model.Absolute).Select(ModelGrid.Point).Sample(static (distance, origin) => {
            using PointCloud cloud = new();
            cloud.Add(origin + new Vector3d(0, 0, 40), Vector3d.YAxis);
            cloud.Add(origin, Vector3d.XAxis);
            Point3d query = origin + distance * Vector3d.ZAxis;
            double limit = query.DistanceTo(origin);

            Assert.Empty(Closest.Foot(cloud, query, Some(limit / 2d)).ThrowIfFail().ToSeq());
            ClosestPoint found = Assert.Single(Closest.Foot(cloud, query, Some(limit)).ThrowIfFail().ToSeq());
            Assert.Equal(origin, found.Point);
            ComponentIndex component = Assert.Single(found.Component.ToSeq());
            Assert.Equal((ComponentIndexType.PointCloudPoint, 1), (component.ComponentIndexType, component.Index));
            Assert.Empty(found.Parameters);
            Assert.Equal(Vector3d.XAxis, Assert.Single(found.Normal.ToSeq()));
            Assert.Equal(origin, Assert.Single(Closest.Foot(cloud, query, Some(2d * limit)).ThrowIfFail().ToSeq()).Point);
        });

    [Fact]
    public void PlaneSurfaceClosestPointHonorsTheOptionalDistanceAfterProjecting() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 12));
        Point3d query = new(3, 7, 5);

        Assert.Empty(Closest.Foot(surface, query, Some(4.9)).ThrowIfFail().ToSeq());
        ClosestPoint closest = Assert.Single(Closest.Foot(surface, query, Some(5d)).ThrowIfFail().ToSeq());
        Assert.InRange(closest.Point.DistanceTo(new Point3d(3, 7, 0)), 0d, ModelGrid.Model.Absolute);
        Assert.Collection(closest.Parameters, static u => Assert.Equal(3d, u, ModelGrid.Model.Absolute), static v => Assert.Equal(7d, v, ModelGrid.Model.Absolute));
        Assert.True(closest.Component.IsNone);
    }

    [Fact]
    public async Task EmptyUnboundedSearchIsMissingButAnEmptyBoundedSearchIsNotAnError() {
        using LineCurve line = new(Point3d.Origin, new Point3d(10, 0, 0));

        Assert.Equal(RhinoReason.Missing, (await new Closest.ToAny([]).Run(line).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);
        Assert.Empty((await RhinoHost.RunAsync(new Closest.ToAny([]) { Within = Some(2d) }.Run(line))).ToSeq());
    }

    [Fact]
    public async Task EmptyPointCloudAlsoDistinguishesABoundedMissFromUnboundedFailure() {
        using PointCloud cloud = new();

        Assert.Equal(RhinoReason.Missing, (await new Closest.ToPoint(Point3d.Origin).Run(cloud).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);
        Assert.Empty((await RhinoHost.RunAsync(new Closest.ToPoint(Point3d.Origin) { Within = Some(2d) }.Run(cloud))).ToSeq());
    }

    [Fact]
    public async Task CurveSearchReturnsTheWinningCandidateAndBothClosestPoints() {
        using LineCurve source = new(new Point3d(0, 0, 0), new Point3d(10, 0, 0));
        using LineCurve farther = new(new Point3d(8, 5, 9), new Point3d(8, 5, 12));
        using LineCurve closer = new(new Point3d(3, 0, 2), new Point3d(3, 0, 4));
        Seq<GeometryBase> candidates = [farther, closer];

        ClosestPair found = Assert.Single((await RhinoHost.RunAsync(new Closest.ToAny(candidates).Run(source))).ToSeq());

        Assert.Same(closer, candidates[Assert.Single(found.Candidate.ToSeq())]);
        Assert.InRange(found.OnSubject.Point.DistanceTo(new Point3d(3, 0, 0)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(found.OnOther.Point.DistanceTo(new Point3d(3, 0, 2)), 0d, ModelGrid.Model.Absolute);
        Assert.Empty((await RhinoHost.RunAsync(new Closest.ToAny(candidates) { Within = Some(1d) }.Run(source))).ToSeq());
    }

    [Theory]
    [InlineData(3d, PointContainment.Inside)]
    [InlineData(0d, PointContainment.Coincident)]
    [InlineData(-1d, PointContainment.Outside)]
    public void SolidInteriorDistinguishesInsideBoundaryAndOutside(double x, PointContainment expected) {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 8, 10, 12)).ToBrep();

        Assert.Equal(expected, Interior.Solid.Validated(box).ThrowIfFail().Contains(ModelGrid.Model, new Point3d(x, 2, 4)).ThrowIfFail());
    }

    [Fact]
    public void OpenMeshAndOpenBrepCannotSupplyAVolumetricInterior() {
        using Mesh mesh = FieldTriangle();
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        using Brep sheet = surface.ToBrep();

        Assert.Equal(RhinoReason.Invalid, Interior.Closed.Validated(mesh).RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Equal(RhinoReason.Invalid, Interior.Solid.Validated(sheet).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    // --- [SHAPES]

    [Fact]
    public void LinearRecognitionPreservesBothEndpointsInTheirOriginalOrder()
        => ModelGrid.CollinearTriple.Sample(static points => {
            using LineCurve line = new(points.First, points.Third);
            RecognizedCurve.Linear shape = Assert.IsType<RecognizedCurve.Linear>(Assert.Single(RecognizedCurve.Of(ModelGrid.Model, line).ToSeq()));

            Assert.InRange(shape.Value.From.DistanceTo(points.First), 0d, ModelGrid.Model.Absolute);
            Assert.InRange(shape.Value.To.DistanceTo(points.Third), 0d, ModelGrid.Model.Absolute);
        });

    [Fact]
    public void PolygonalRecognitionRetainsEveryCorner() {
        Point3d[] corners = [new(0, 0, 0), new(4, 0, 0), new(6, 7, 0), new(0, 0, 0)];
        using PolylineCurve curve = new(corners);

        RecognizedCurve.Polygonal shape = Assert.IsType<RecognizedCurve.Polygonal>(Assert.Single(RecognizedCurve.Of(ModelGrid.Model, curve).ToSeq()));

        Assert.Equal(corners, shape.Value.ToArray());
    }

    [Fact]
    public void CircleRecognitionIsNotAnArcAndPreservesItsCenterAndRadius()
        => ModelGrid.Point.Select(ModelGrid.Size).Sample(static (center, radius) => {
            using ArcCurve curve = new(new Circle(center, radius));

            RecognizedCurve.Circular shape = Assert.IsType<RecognizedCurve.Circular>(Assert.Single(RecognizedCurve.Of(ModelGrid.Model, curve).ToSeq()));

            Assert.InRange(shape.Value.Center.DistanceTo(center), 0d, ModelGrid.Model.Absolute);
            Assert.Equal(radius, shape.Value.Radius, ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task ArcRecognitionAndLoweringPreserveItsSweepRatherThanClosingItIntoACircle() {
        using ArcCurve curve = new(new Arc(new Circle(new Point3d(4, 7, -2), 9d), Math.PI / 3d));

        RecognizedCurve.Arcuate shape = Assert.IsType<RecognizedCurve.Arcuate>(Assert.Single(RecognizedCurve.Of(ModelGrid.Model, curve).ToSeq()));
        using Curve lowered = await RhinoHost.RunAsync(Assert.Single(shape.ToCurve().ToSeq()));

        Assert.Equal(Math.PI / 3d, shape.Value.Angle, ModelGrid.Model.Angle);
        Assert.Equal(3d * Math.PI, lowered.GetLength(), ModelGrid.Model.Absolute);
        Assert.False(lowered.IsClosed);
        Assert.InRange(lowered.PointAtStart.DistanceTo(new Point3d(13, 7, -2)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(lowered.PointAtEnd.DistanceTo(new Point3d(8.5, 7 + 4.5 * Math.Sqrt(3d), -2)), 0d, ModelGrid.Model.Absolute);
    }

    [Fact]
    public void EllipticRecognitionPreservesBothSemiaxesAndCenter() {
        Plane plane = new(new Point3d(3, -8, 2), Vector3d.XAxis);
        using NurbsCurve curve = new Ellipse(plane, 7d, 3d).ToNurbsCurve();

        RecognizedCurve.Elliptic shape = Assert.IsType<RecognizedCurve.Elliptic>(Assert.Single(RecognizedCurve.Of(ModelGrid.Model, curve).ToSeq()));

        Assert.InRange(shape.Value.Center.DistanceTo(plane.Origin), 0d, ModelGrid.Model.Absolute);
        Assert.Equal(3d, Math.Min(shape.Value.Radius1, shape.Value.Radius2), ModelGrid.Model.Absolute);
        Assert.Equal(7d, Math.Max(shape.Value.Radius1, shape.Value.Radius2), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task SphericalSurfaceRecognitionAndBothLoweringsPreserveTheSphereLocus() {
        Point3d center = new(3, -7, 11);
        using NurbsSurface source = new Sphere(center, 6d).ToNurbsSurface();
        Option<RecognizedSurface> recognized = await RhinoHost.RunAsync(RecognizedSurface.Of(ModelGrid.Model, source));
        RecognizedSurface.Spherical shape = Assert.IsType<RecognizedSurface.Spherical>(Assert.Single(recognized.ToSeq()));
        Sphere sphere = shape.Value;

        Assert.InRange(sphere.Center.DistanceTo(center), 0d, ModelGrid.Model.Absolute);
        Assert.Equal(6d, sphere.Radius, ModelGrid.Model.Absolute);
        using Surface nurbs = await RhinoHost.RunAsync(Assert.Single(shape.ToSurface(revolved: false).ToSeq()));
        using Surface revolved = await RhinoHost.RunAsync(Assert.Single(shape.ToSurface(revolved: true).ToSeq()));
        Assert.IsType<NurbsSurface>(nurbs);
        Assert.IsType<RevSurface>(revolved);
        Assert.All(Seq(nurbs, revolved), surface =>
            Assert.All(Enumerable.Range(0, 5).SelectMany(static u => Enumerable.Range(0, 5).Select(v => (U: u / 4d, V: v / 4d))), uv =>
                Assert.Equal(6d, surface.PointAt(surface.Domain(0).ParameterAt(uv.U), surface.Domain(1).ParameterAt(uv.V)).DistanceTo(center), ModelGrid.Model.Absolute)));
    }

    [Fact]
    public async Task FiniteCylinderIsRecognizedWithItsRadiusAndHeight() {
        Plane plane = new(new Point3d(4, -8, 5), Vector3d.YAxis);
        using NurbsSurface surface = new Cylinder(new Circle(plane, 3d), 11d).ToNurbsSurface();

        await AssertPrimitiveAsync(surface, typeof(Cylinder), 3d, 11d);
    }

    [Fact]
    public async Task ConeIsRecognizedWithItsBaseRadiusAndHeight() {
        Plane plane = new(new Point3d(7, 2, -4), Vector3d.XAxis);
        using NurbsSurface surface = new Cone(plane, 11d, 3d).ToNurbsSurface();

        await AssertPrimitiveAsync(surface, typeof(Cone), 3d, 11d);
    }

    [Fact]
    public async Task TorusIsRecognizedWithDistinctMajorAndMinorRadii() {
        Plane plane = new(new Point3d(-2, 7, 5), Vector3d.YAxis);
        using NurbsSurface surface = new Torus(plane, 11d, 3d).ToNurbsSurface();

        await AssertPrimitiveAsync(surface, typeof(Torus), 11d, 3d);
    }

    [Fact]
    public async Task PlaneHasThePlanarShapeAndNoAnalyticPrimitive() {
        Plane plane = new(new Point3d(3, 5, 7), new Vector3d(1, 2, 3));
        using PlaneSurface surface = new(plane, new Interval(0, 8), new Interval(0, 12));

        RecognizedSurface.Planar shape = Assert.IsType<RecognizedSurface.Planar>(Assert.Single((await RhinoHost.RunAsync(RecognizedSurface.Of(ModelGrid.Model, surface))).ToSeq()));

        Assert.InRange(Math.Abs(shape.Value.DistanceTo(plane.Origin)), 0d, ModelGrid.Model.Absolute);
        Assert.Equal(1d, Math.Abs(shape.Value.Normal * plane.Normal), ModelGrid.Model.Absolute);
    }

    private static async Task AssertPrimitiveAsync(Surface surface, Type kind, double first, double second) {
        RecognizedSurface recognized = Assert.Single((await RhinoHost.RunAsync(RecognizedSurface.Of(ModelGrid.Model, surface))).ToSeq());
        (Type actualKind, double actualFirst, double actualSecond) = recognized switch {
            RecognizedSurface.Conical { Value: var cone } => (typeof(Cone), cone.Radius, Math.Abs(cone.Height)),
            RecognizedSurface.Cylindrical { Value: var cylinder } => (typeof(Cylinder), cylinder.Radius, cylinder.TotalHeight),
            RecognizedSurface.Spherical { Value: var sphere } => (typeof(Sphere), sphere.Radius, 0d),
            RecognizedSurface.Toroidal { Value: var torus } => (typeof(Torus), torus.MajorRadius, torus.MinorRadius),
            RecognizedSurface.Planar or RecognizedSurface.Extruded => (recognized.GetType(), double.NaN, double.NaN),
        };

        Assert.Equal(kind, actualKind);
        Assert.Equal(first, actualFirst, ModelGrid.Model.Absolute);
        Assert.Equal(second, actualSecond, ModelGrid.Model.Absolute);
    }

    // --- [SUBDS]

    [Fact]
    public async Task BridgingTwoEdgesOfOneBoundaryIsRepeatedAndLeavesItsFacesUntouched() {
        using SubD subd = Caps(new MeshFace(4, 5, 6, 7));
        uint[] bottomEdges = [.. subd.Edges.Where(static edge => AtHeight(edge, 0d)).Select(static edge => edge.Id)];

        Assert.Equal(4, bottomEdges.Length);
        SubDEdit.Bridge bridge = new(await BoundaryAsync(subd, bottomEdges[0]), await BoundaryAsync(subd, bottomEdges[1]));
        Fault<RhinoReason> fault = (await bridge.Run(ModelGrid.Model, subd).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Repeated, fault.Reason);
        Assert.Equal((2, 8), (subd.Faces.Count, subd.Edges.Count));
    }

    [Fact]
    public async Task BridgingBoundariesWithUnequalEdgeCountsIsMismatched() {
        using SubD subd = Caps(new MeshFace(4, 5, 6));
        uint bottomEdge = subd.Edges.First(static edge => AtHeight(edge, 0d)).Id;
        uint topEdge = subd.Edges.First(static edge => AtHeight(edge, 8d)).Id;

        Assert.Equal(4, subd.Edges.Count(static edge => AtHeight(edge, 0d)));
        Assert.Equal(3, subd.Edges.Count(static edge => AtHeight(edge, 8d)));
        SubDEdit.Bridge bridge = new(await BoundaryAsync(subd, bottomEdge), await BoundaryAsync(subd, topEdge));
        Fault<RhinoReason> fault = (await bridge.Run(ModelGrid.Model, subd).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Mismatched, fault.Reason);
        Assert.Equal((2, 7), (subd.Faces.Count, subd.Edges.Count));
    }

    [Fact]
    public async Task BridgingOppositelyOrientedLoopsPairsCorrespondingCornersAndClosesTheSubD() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        uint bottomEdge = caps.Edges.Single(static edge => AtHeight(edge, 0d) && edge.VertexFrom.ControlNetPoint.Y is 0d && edge.VertexTo.ControlNetPoint.Y is 0d).Id;
        uint topEdge = caps.Edges.Single(static edge => AtHeight(edge, 8d) && edge.VertexFrom.ControlNetPoint.Y is 0d && edge.VertexTo.ControlNetPoint.Y is 0d).Id;

        SubDEdit.Bridge bridge = new(await BoundaryAsync(caps, bottomEdge), await BoundaryAsync(caps, topEdge));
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

    private static async Task<SubDChain> BoundaryAsync(SubD subd, uint edge) => Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(subd, new ChainSeed.Boundary(edge))));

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
