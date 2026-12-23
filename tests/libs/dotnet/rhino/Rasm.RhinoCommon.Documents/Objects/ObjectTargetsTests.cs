using Rasm.RhinoCommon.Documents.Objects;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ObjectTargetsTests {
    [Fact]
    public async Task OverlappingLayerAndTypeFiltersExecuteTheEditOncePerMatchingObject() {
        (Guid onLayer, Guid both, Guid byType, Seq<Guid> edited, Guid[]? hidden) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from attributes in use(doc.CreateDefaultAttributes)
            let layer = attributes.LayerIndex
            let curve = doc.Objects.AddLine(Point3d.Origin, new Point3d(1, 0, 0), attributes)
            let point = doc.Objects.AddPoint(Point3d.Origin, attributes)
            from other in use(doc.CreateDefaultAttributes)
            from placed in IO.lift(() => { other.LayerIndex = doc.Layers.Add(); })
            let matching = doc.Objects.AddPoint(new Point3d(0, 2, 0), other)
            let outside = doc.Objects.AddLine(Point3d.Origin, new Point3d(0, 0, 3), other)
            let target = new ObjectTarget.All(new ObjectEnumeratorSettings { LayerIndexFilter = layer }, new ObjectEnumeratorSettings { ObjectTypeFilter = ObjectType.Point })
            from changed in target.Each(doc, obj => doc.Objects.Hide(obj.Id, ignoreLayerMode: false))
            select (curve, point, matching, changed,
                Seq(curve, point, matching, outside).Filter(id => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false).IsHidden).ToArray())));

        Guid[] expected = [onLayer, both, byType];
        Assert.Equal<Guid>(expected.Order(), edited.Order());
        Assert.Equal<Guid>(expected.Order(), hidden.Order());
    }
}
