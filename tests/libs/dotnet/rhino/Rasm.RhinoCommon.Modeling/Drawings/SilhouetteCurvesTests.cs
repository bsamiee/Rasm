using Rasm.RhinoCommon.Modeling.Drawings;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Drawings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SilhouetteCurvesTests {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ASpheresApparentContourMovesTowardAFiniteEye(bool perspective) {
        Point3d center = new(7, -3, 2);
        using Brep sphere = new Sphere(center, 5d).ToBrep();
        Assert.NotNull(sphere);
        SilhouetteEye eye = perspective ? center + 13d * Vector3d.ZAxis : -Vector3d.ZAxis;
        using SilhouetteShapes result = await RhinoHost.RunAsync(new SilhouetteCurves.Seen(eye, SilhouetteType.Tangent).Run(ModelGrid.Model, sphere));
        double radius = perspective ? 60d / 13d : 5d;
        double height = center.Z + (perspective ? 25d / 13d : 0d);
        Assert.Equal(double.Tau * radius, result.Values.Sum(static curve => curve.GetLength()), double.Tau * ModelGrid.Model.Absolute);
        Assert.Equal(result.Values.Count, result.Kinds.Count);
        Assert.All(result.Values, (curve, index) => {
            Assert.Equal(SilhouetteType.Tangent, result.Kinds[index].Kind);
            BoundingBox bounds = curve.GetBoundingBox(accurate: true);
            Assert.Equal(height, bounds.Min.Z, ModelGrid.Model.Absolute);
            Assert.Equal(height, bounds.Max.Z, ModelGrid.Model.Absolute);
        });
    }
}
