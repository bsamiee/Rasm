using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Annotation;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Annotation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HiddenLineObjectsTests {
    [Fact]
    public async Task CombinedSilhouettesUseTheCutWeightBeforeTangentAndOmitDuplicates() {
        HiddenLine tangent = new(HiddenLineDrawingSegment.Visibility.Visible, SilhouetteType.Tangent | SilhouetteType.Crease,
            None, ComponentIndex.Unset, None, SceneSilhouette: false, []);
        HiddenLine cut = tangent with { Kind = tangent.Kind | SilhouetteType.SectionCut };
        HiddenLine duplicate = cut with { Visibility = HiddenLineDrawingSegment.Visibility.Duplicate };
        double[] weights = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from first in use(static () => new LineCurve(Point3d.Origin, new Point3d(2, 0, 0)))
            from second in use(static () => new LineCurve(Point3d.Origin, new Point3d(0, 3, 0)))
            from attributes in use(doc.CreateDefaultAttributes)
            from ids in HiddenLineObjects.Draw(doc, [(first, tangent), (second, duplicate), (second, cut)],
                LineGroup.Group050, Transform.Translation(5, 7, 11), attributes)
            select ids.Map(id => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false).Attributes.PlotWeight).ToArray()));

        Assert.Equal([0.25d, 1d], weights);
    }
}
