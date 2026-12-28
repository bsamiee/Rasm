using Rasm.Drafting.Linework;
using Rasm.RhinoCommon.Documents.Annotation;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Annotation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DrawnCurveTests {
    [Fact]
    public async Task ACurveWithoutARoleIsNotDrawnAndAStrokeReplacesItsRolesWeight() {
        StrokeStyle outline = LineGroup.Group050.Stroke(LineRole.Outline);
        (double Weight, Point3d End)[] drawn = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from first in use(static () => new LineCurve(Point3d.Origin, new Point3d(2, 0, 0)))
            from second in use(static () => new LineCurve(Point3d.Origin, new Point3d(0, 3, 0)))
            from attributes in use(doc.CreateDefaultAttributes)
            from ids in DrawnCurve.Draw(doc, [
                new DrawnCurve(first, LineRole.Tangent), new DrawnCurve(second, None), new DrawnCurve(second, LineRole.Cut),
                new DrawnCurve(first, LineRole.Tangent) { Stroke = outline },
            ], LineGroup.Group050, Transform.Translation(5, 7, 11), attributes)
            select ids.Map(id => Assert.IsType<CurveObject>(doc.Objects.FindId(id))).Map(static curve => (curve.Attributes.PlotWeight, curve.CurveGeometry.PointAtEnd)).ToArray()));

        Assert.Equal([(0.25d, new Point3d(7, 7, 11)), (1d, new Point3d(5, 10, 11)), (0.5d, new Point3d(7, 7, 11))], drawn);
    }
}
