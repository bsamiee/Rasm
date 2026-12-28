using CsCheck;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DeformedTests {
    [Fact]
    public async Task ConcurrentUsesOfOneMorphKeepTheCallbackFailureWithItsOwnCurve() {
        using LineCurve left = new(new Point3d(-4, 1, 0), new Point3d(-1, 0, 0));
        using LineCurve right = new(new Point3d(1, 0, 0), new Point3d(4, 1, 0));
        FormatException cause = new();
        Deformed<Curve> lift = new(new Morph.Function(point => point.X < 0d ? throw cause : point + 5d * Vector3d.ZAxis));
        Fin<Curve>[] results = await Fixtures.TogetherAsync(
            () => RhinoHost.RunSafeAsync(lift.Run(ModelGrid.Model, left)),
            () => RhinoHost.RunSafeAsync(lift.Run(ModelGrid.Model, right)));
        using Curve lifted = results[1].ThrowIfFail();
        Assert.Same(cause, results[0].RequireFailure().ToException());
        RhinoHost.PointsClose(new Point3d(4, 1, 5), lifted.PointAtEnd, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ADeformedExtrusionBecomesABrepWithItsUserText() {
        using ArcCurve profile = new(new Circle(Plane.WorldXY, 2d));
        using Extrusion column = Extrusion.Create(profile, 6d, cap: true);
        Assert.NotNull(column);
        Assert.True(column.SetUserString("Section", "C4"));
        using GeometryBase moved = await RhinoHost.RunAsync(
            new Deformed<GeometryBase>(new Morph.Function(static point => point + 7d * Vector3d.XAxis)).Run(ModelGrid.Model, column));
        Brep solid = Assert.IsType<Brep>(moved);
        Assert.Equal("C4", solid.GetUserString("Section"));
        Assert.Equal(double.Pi * 24d, solid.GetVolume(), solid.GetArea() * ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(7, 0, 3), solid.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
    }

    [Fact]
    public Task AReflectedSolidStillFacesOut()
        => ModelGrid.Mirror.SampleAsync(static async mirror => {
            BoundingBox bounds = new(0, 0, 0, 5, 7, 9);
            using Mesh facets = Mesh.CreateFromBox(bounds, 1, 1, 1);
            using Brep body = bounds.ToBrep();
            using Mesh reflectedFacets = await RhinoHost.RunAsync(new Transformed<Mesh>(mirror).Run(ModelGrid.Model, facets));
            using Brep reflectedBody = await RhinoHost.RunAsync(new Transformed<Brep>(mirror).Run(ModelGrid.Model, body));
            Assert.Equal(new MeshManifold.Solid(Outward: true), await RhinoHost.RunAsync(MeshManifold.Of(reflectedFacets)));
            Assert.Equal(BrepSolidOrientation.Outward, reflectedBody.SolidOrientation);
        }, iter: 24);
}
