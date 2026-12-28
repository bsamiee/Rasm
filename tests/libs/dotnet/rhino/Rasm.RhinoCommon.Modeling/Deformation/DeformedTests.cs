using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DeformedTests(Fixtures fixtures) {
    [Fact]
    public async Task ConcurrentUsesOfOneMorphKeepTheCallbackFailureWithItsOwnCurve() {
        using NurbsCurve left = NurbsCurve.Create(periodic: false, 3, [new(-4, 1, 0), new(-3, 2, 1), new(-2, 1, 1), new(-1, 0, 0)]);
        Assert.NotNull(left);
        using NurbsCurve right = NurbsCurve.Create(periodic: false, 3, [new(1, 0, 0), new(2, 1, 1), new(3, 2, 1), new(4, 1, 0)]);
        Assert.NotNull(right);
        FormatException cause = new();
        Deformed<NurbsCurve> deform = new(new Morph.Function(point =>
            point.X < 0d ? throw cause : point + 5d * Vector3d.YAxis) { PreserveStructure = true });
        Fin<Shapes<NurbsCurve>>[] results = await Fixtures.TogetherAsync(
            () => RhinoHost.RunSafeAsync(deform.Run(ModelGrid.Model, left)),
            () => RhinoHost.RunSafeAsync(deform.Run(ModelGrid.Model, right)));
        using Shapes<NurbsCurve> made = results[1].ThrowIfFail();
        Assert.Same(cause, results[0].RequireFailure().ToException());
        Assert.Equal(new Point3d(-4, 1, 0), left.PointAtStart);
        NurbsCurve shifted = Assert.Single(made.Values);
        Assert.All(Enumerable.Range(0, 11), index => {
            double parameter = right.Domain.ParameterAt(index / 10d);
            Point3d expected = right.PointAt(parameter) + 5d * Vector3d.YAxis;
            RhinoHost.PointsClose(expected, shifted.PointAt(parameter), ModelGrid.Model.Absolute);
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
            from written in ObjectEdits.Edit<GeometryBase>(doc, new ObjectTarget.Ids([id]), _ => [new Deformed<GeometryBase>(shift).Stepped(ModelGrid.Model)])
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
    public Task ReflectingABrepOrMeshPreservesItsOutwardBoundary()
        => ModelGrid.Mirror.Select(Gen.Bool).SampleAsync(static async (mirror, mesh) => {
            BoundingBox bounds = new(Point3d.Origin, new Point3d(5d, 7d, 9d));
            using GeometryBase source = mesh
                ? Mesh.CreateFromBox(bounds, 1, 1, 1)
                : Assert.IsType<Brep>(new Box(bounds).ToBrep());
            using GeometryBase reflected = await RhinoHost.RunAsync(
                new Transformed<GeometryBase>(mirror).Single(ModelGrid.Model, source));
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
