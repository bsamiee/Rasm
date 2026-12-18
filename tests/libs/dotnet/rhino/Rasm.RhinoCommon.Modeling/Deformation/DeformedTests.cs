using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rhino;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DeformedTests(Fixtures fixtures) {

    [Fact]
    public async Task AnUnsetSmoothingFactorIsRefusedBeforeEditingTheCurve() {
        using PolylineCurve corner = new([Point3d.Origin, new(3, 0, 0), new(3, 2, 0)]);
        _ = await Expect.FailReasonAsync(new Smoothing(RhinoMath.UnsetValue).Curves.Run(corner), RhinoReason.OutOfRange);
    }

    // --- [CALLBACKS]

    [Fact]
    public async Task ConcurrentUsesOfOneMorphKeepTheCallbackFailureWithItsOwnCurve() {
        using NurbsCurve left = NurbsCurve.Create(periodic: false, 3, [new(-4, 1, 0), new(-3, 2, 1), new(-2, 1, 1), new(-1, 0, 0)]);
        Assert.NotNull(left);
        using NurbsCurve right = NurbsCurve.Create(periodic: false, 3, [new(1, 0, 0), new(2, 1, 1), new(3, 2, 1), new(4, 1, 0)]);
        Assert.NotNull(right);
        Deformed<NurbsCurve> deform = new(new Morph.Function(static point =>
            point.X < 0d ? throw new FormatException() : point + 5d * Vector3d.YAxis) { PreserveStructure = true });
        Fin<Shapes<NurbsCurve>>[] results = await Fixtures.TogetherAsync(
            () => RhinoHost.RunSafeAsync(deform.Run(ModelGrid.Model, left)),
            () => RhinoHost.RunSafeAsync(deform.Run(ModelGrid.Model, right)));
        using Shapes<NurbsCurve> made = results[1].ThrowIfFail();
        Fault<RhinoReason> refused = Expect.FailedReason(results[0], RhinoReason.Declined);
        Assert.True(refused.Inner.Exists(static inner => inner.HasException<FormatException>()));
        Assert.Equal(new Point3d(-4, 1, 0), left.PointAtStart);
        NurbsCurve shifted = Assert.Single(made.Values);
        Assert.All(Enumerable.Range(0, 11), index => {
            double parameter = right.Domain.ParameterAt(index / 10d);
            Point3d expected = right.PointAt(parameter) + 5d * Vector3d.YAxis;
            RhinoHost.PointsClose(expected, shifted.PointAt(parameter), ModelGrid.Model.Absolute);
        });
    }

    // --- [DOCUMENT_OBJECTS]

    [Fact]
    public async Task AnInPlaceMorphCannotOverwriteANewerObjectThatKeptTheSameId() {
        Line revision = new(new Point3d(2, 3, 0), new Point3d(2, 11, 0));
        (Guid original, Fin<Guid> result, Point3d start, Point3d end) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddLine(new Line(Point3d.Origin, new Point3d(6, 0, 0))))
            let replacement = new Lazy<bool>(() => doc.Objects.Replace(id, revision))
            let move = new Morph.Function(point => replacement.Value ? point + Vector3d.ZAxis : Point3d.Unset)
            from write in DeformedObjects.Apply(doc, ModelGrid.Model, id, move, rigid: true).Try().Run().As()
            let surviving = Assert.IsType<Curve>(doc.Objects.FindGeometry(id), exactMatch: false)
            select (id, write, surviving.PointAtStart, surviving.PointAtEnd)));
        Assert.Equal(original, Assert.IsType<Guid>(Expect.FailedReason(result, RhinoReason.Mismatched).Subject));
        Assert.Equal((revision.From, revision.To), (start, end));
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
            from written in DeformedObjects.Apply(doc, ModelGrid.Model, id, shift)
            from saved in RhinoHost.Write(doc, path)
            select (id, written, grouped)));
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
            from copy in DeformedObjects.Apply(doc, ModelGrid.Model, id, new Morph.Function(point => point + shift), rigid: true, copy: true)
            let before = Assert.IsType<Curve>(doc.Objects.FindGeometry(id), exactMatch: false)
            let after = Assert.IsType<Curve>(doc.Objects.FindGeometry(copy), exactMatch: false)
            select (id, copy, before.PointAtStart, after.PointAtEnd)));
        Assert.NotEqual(original, duplicate);
        RhinoHost.PointsClose(source.From, start, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(source.To + shift, end, ModelGrid.Model.Absolute);
    }

    // --- [REFLECTIONS]

    [Fact]
    public Task ReflectingABrepOrMeshPreservesItsOutwardBoundary()
        => ModelGrid.Mirror.Select(Gen.Bool).SampleAsync(static async (mirror, mesh) => {
            BoundingBox bounds = new(Point3d.Origin, new Point3d(5d, 7d, 9d));
            using GeometryBase source = mesh
                ? Mesh.CreateFromBox(bounds, 1, 1, 1)
                : Assert.IsType<Brep>(new Box(bounds).ToBrep());
            using GeometryBase reflected = await RhinoHost.RunAsync(
                new Transformed<GeometryBase>(mirror).Run(ModelGrid.Model, source).Bind(static made => made.Only));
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
