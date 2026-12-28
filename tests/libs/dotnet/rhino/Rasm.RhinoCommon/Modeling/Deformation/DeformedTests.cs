using CsCheck;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rhino;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Modeling.Deformation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DeformedTests(Fixtures fixtures) {
    [Fact]
    public async Task AnUnsetSmoothingFactorIsRefusedBeforeEditingTheCurve() {
        using PolylineCurve corner = new([Point3d.Origin, new(3, 0, 0), new(3, 2, 0)]);
        _ = await Expect.FailReasonAsync(new Smoothed(RhinoMath.UnsetValue).Run(ModelGrid.Model, corner), RhinoReason.OutOfRange);
    }

    [Fact]
    public async Task ConcurrentUsesOfOneMorphKeepTheCallbackFailureWithItsOwnCurve() {
        using NurbsCurve left = NurbsCurve.Create(periodic: false, 3, [new(-4, 1, 0), new(-3, 2, 1), new(-2, 1, 1), new(-1, 0, 0)]);
        Assert.NotNull(left);
        using NurbsCurve right = NurbsCurve.Create(periodic: false, 3, [new(1, 0, 0), new(2, 1, 1), new(3, 2, 1), new(4, 1, 0)]);
        Assert.NotNull(right);
        FormatException cause = new();
        Deformed deform = new(new Morph.Function(point =>
            point.X < 0d ? throw cause : point + 5d * Vector3d.YAxis) { PreserveStructure = true });
        Fin<NurbsCurve>[] results = await Fixtures.TogetherAsync(
            () => RhinoHost.RunSafeAsync(deform.Run<NurbsCurve>(ModelGrid.Model, left)),
            () => RhinoHost.RunSafeAsync(deform.Run<NurbsCurve>(ModelGrid.Model, right)));
        using NurbsCurve shifted = results[1].ThrowIfFail();
        Assert.Same(cause, results[0].RequireFailure().ToException());
        Assert.Equal(new Point3d(-4, 1, 0), left.PointAtStart);
        Assert.All(Enumerable.Range(0, 11), index => {
            double parameter = right.Domain.ParameterAt(index / 10d);
            RhinoHost.PointsClose(right.PointAt(parameter) + 5d * Vector3d.YAxis, shifted.PointAt(parameter), ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task AnInPlaceDeformationKeepsTheExtrusionsIdentityGroupAndUserTextAfterReopening() {
        string path = await fixtures.PathAsync("column.3dm");
        using ArcCurve profile = new(new Circle(Plane.WorldXY, 2d));
        using Extrusion extrusion = Extrusion.Create(profile, 6d, cap: true);
        Assert.NotNull(extrusion);
        Guid section = Guid.NewGuid();
        Assert.True(extrusion.SetUserString(nameof(section), section.ToString()));
        Morph shift = new Morph.Function(static point => point + 7d * Vector3d.XAxis);
        (Guid original, Guid changed, int group) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddExtrusion(extrusion))
            from grouped in IO.lift(() => doc.Groups.Add([id]))
            from written in ObjectEdits.Edit<GeometryBase>(doc, new ObjectTarget.Ids([id]), _ => [new Deformed(shift).Stepped(ModelGrid.Model)])
            from saved in RhinoHost.Write(doc, path)
            select (id, Assert.Single(written), grouped)));
        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        File3dmObject column = Assert.Single(reopened.Objects);
        Assert.Equal(original, changed);
        Assert.Equal(original, column.Attributes.ObjectId);
        Assert.Equal([group], Assert.IsType<int[]>(column.Attributes.GetGroupList()));
        Brep solid = Assert.IsType<Brep>(column.Geometry);
        Assert.Equal(section, Guid.Parse(Assert.IsType<string>(solid.GetUserString(nameof(section)))));
        using VolumeMassProperties mass = Assert.IsType<VolumeMassProperties>(VolumeMassProperties.Compute(solid));
        RhinoHost.PointsClose(new Point3d(7, 0, 3), mass.Centroid, ModelGrid.Model.Absolute);
        Assert.Equal(double.Pi * 24d, mass.Volume, solid.GetArea() * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task CopyingARigidMorphKeepsBothIdentitiesAndMovesOnlyTheNewCurve() {
        Line source = new(new Point3d(1, -3, 2), new Point3d(4, -3, 6));
        Vector3d shift = new(-4, 9, 3);
        (Guid original, Guid duplicate, Point3d start, Point3d end) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddLine(source))
            from moves in new Morph.Function(point => point + shift).With(ModelGrid.Model, prepared => prepared.Placements([source.PointAt(0.5)]))
            from copies in ObjectEdits.Transform(doc, new ObjectTarget.Ids([id]), Assert.Single(moves), deleteOriginal: false)
            let copy = Assert.Single(copies)
            let before = Assert.IsType<Curve>(doc.Objects.FindGeometry(id), exactMatch: false)
            let after = Assert.IsType<Curve>(doc.Objects.FindGeometry(copy), exactMatch: false)
            select (id, copy, before.PointAtStart, after.PointAtEnd)));
        Assert.NotEqual(original, duplicate);
        RhinoHost.PointsClose(source.From, start, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(source.To + shift, end, ModelGrid.Model.Absolute);
    }

    [Fact]
    public Task ReflectingABrepOrMeshPreservesItsOutwardBoundary()
        => ModelGrid.Mirror.Select(Gen.Bool).SampleAsync(static async (mirror, mesh) => {
            BoundingBox bounds = new(Point3d.Origin, new Point3d(5d, 7d, 9d));
            using GeometryBase source = mesh
                ? Assert.IsType<Mesh>(Mesh.CreateFromBox(bounds, 1, 1, 1))
                : Assert.IsType<Brep>(new Box(bounds).ToBrep());
            using GeometryBase reflected = await RhinoHost.RunAsync(
                new Transformed(mirror).Run(ModelGrid.Model, source));
            Point3d center = mirror * bounds.Center;

            double outward = reflected switch {
                Brep { SolidOrientation: BrepSolidOrientation.Outward } => 1d,
                Mesh facets => facets.Faces.Min(face => {
                    Point3d a = facets.Vertices.Point3dAt(face.A);
                    Vector3d along = facets.Vertices.Point3dAt(face.B) - a;
                    Vector3d across = facets.Vertices.Point3dAt(face.C) - a;
                    return Vector3d.CrossProduct(along, across) * (a - center);
                }),
                _ => 0d,
            };
            Assert.True(outward > 0d);
        }, iter: 24);
}

public sealed class VertexAlignmentTests {
    [Fact]
    public Task AveragingMovesOnlyTheSelectedSeamToItsMidpoint()
        => Gen.Double[0.2d, 0.9d].SampleAsync(static async gap => {
            Point3d firstStart = Point3d.Origin;
            Point3d secondStart = new(0d, gap, 0d);
            Point3d firstSkipped = new(9d, 0d, 0d);
            Point3d secondSkipped = new(9d, gap, 0d);
            using PointCloud first = new([firstStart, firstSkipped]);
            using PointCloud second = new([secondSkipped, secondStart]);
            VertexAlignment align = new() {
                Distance = Some(1.5d * gap),
                Average = true,
                Vertices = [Seq(a: true, b: false), Seq(a: false, b: true)],
            };
            using EditShapes made = await RhinoHost.RunAsync(align.Run(ModelGrid.Model, [first, second]));
            Assert.Equal(Some(2u), made.Affected);
            Point3d midpoint = new(0d, gap / 2d, 0d);
            Assert.Collection(made.Values,
                value => {
                    PointCloud left = Assert.IsType<PointCloud>(value);
                    RhinoHost.PointsClose(midpoint, left[0].Location, ModelGrid.Model.Absolute);
                    Assert.Equal(firstSkipped, left[1].Location);
                },
                value => {
                    PointCloud right = Assert.IsType<PointCloud>(value);
                    RhinoHost.PointsClose(midpoint, right[1].Location, ModelGrid.Model.Absolute);
                    Assert.Equal(secondSkipped, right[0].Location);
                });
            Assert.Equal((firstStart, secondStart), (first[0].Location, second[1].Location));
        }, iter: 24);

    [Fact]
    public async Task AnIncompleteMaskNamesItsSubjectBeforeMovingAnyVertex() {
        using Point point = new(Point3d.Origin);
        using PointCloud cloud = new([new Point3d(0.1, 0, 0), new Point3d(3, 0, 0)]);
        VertexAlignment align = new() { Distance = Some(1d), Vertices = [Seq(value: true), Seq(value: true)] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(align.Run(ModelGrid.Model, [point, cloud]), RhinoReason.Mismatched);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(Point3d.Origin, point.Location);
    }

    [Fact]
    public async Task AlignmentRefusesASubdivisionMaskItCannotHonor() {
        using Mesh surface = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0d, 2d), new Interval(0d, 3d), 2, 2);
        using SubD subdivision = SubD.CreateFromMesh(surface);
        Assert.NotNull(subdivision);
        VertexAlignment align = new() { Distance = Some(1d), Vertices = [toSeq(Enumerable.Repeat(element: false, subdivision.Vertices.Count))] };
        Assert.Equal(Some(0), (await Expect.FailReasonAsync(align.Run(ModelGrid.Model, [subdivision]), RhinoReason.Unsupported)).Index);
    }
}
