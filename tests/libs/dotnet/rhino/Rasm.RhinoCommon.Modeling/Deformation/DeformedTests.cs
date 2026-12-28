using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rhino.FileIO;
using Rhino.Render;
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
    public async Task ADraggedCageCarriesATiledFieldWithEachTileAndItsGlazeUnstretched() {
        Box field = new(Plane.WorldXY, new BoundingBox(-6, -6, -1, 6, 6, 1));
        Seq<Point3d> centers = toSeq(from y in Enumerable.Range(-2, 5) from x in Enumerable.Range(-2, 5) select new Point3d(2.2 * x, 2.2 * y, 0)).Strict();
        Seq<Mesh> tiles = centers.Map(static center => Mesh.CreateFromPlane(new Plane(center, Vector3d.ZAxis), new Interval(-1, 1), new Interval(-1, 1), 2, 2)).Strict();
        MeshEdit.Texture glaze = new(TextureMapping.CreatePlaneMapping(Plane.WorldXY, new Interval(-6, 6), new Interval(-6, 6), new Interval(-1, 1)));
        CageLattice rest = CageLattice.Around(field, (2, 3), (2, 3), (1, 2)).ThrowIfFail();
        using Shapes<Mesh> flat = await RhinoHost.RunAsync(new EditSequence<Mesh>(glaze).Run(ModelGrid.Model, tiles));
        await Laid(2d);
        await Laid(6d);
        Calls.Disposed(tiles);

        async Task Laid(double drag) {
            CageLattice dome = rest.Edited(((1, 1, 0), drag * Vector3d.ZAxis), ((1, 1, 1), drag * Vector3d.ZAxis)).ThrowIfFail();
            using Shapes<Mesh> laid = await RhinoHost.RunAsync(
                new EditSequence<Mesh>(glaze, new Deformed<Mesh>(new Morph.Cage(new CageControl(dome))) { Fit = PieceFit.Rigid }).Run(ModelGrid.Model, tiles));
            Assert.All(laid.Values.AsEnumerable().Index(), row => {
                (int index, Mesh tile) = row;
                Point3d[] corners = tile.Vertices.ToPoint3dArray();
                RhinoHost.PointsClose(dome.At(centers[index]), corners[4], ModelGrid.Model.Absolute);
                Assert.Equal(double.Sqrt(8d), corners[0].DistanceTo(corners[8]), ModelGrid.Model.Absolute);
                Assert.Equal(double.Sqrt(8d), corners[2].DistanceTo(corners[6]), ModelGrid.Model.Absolute);
                Assert.Equal(flat.Values[index].TextureCoordinates.ToArray(), tile.TextureCoordinates.ToArray());
            });
        }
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
