using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ObjectTargetTests {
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

    [Fact]
    public async Task FormerMembersOfADeletedOrEditedBlockAreFoundOnlyAmongDeletedObjects()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc => {
            Guid Member(Guid definition) => Assert.Single(Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(definition)).GetObjects()).Id;
            return from first in use(static () => new Point(new Point3d(2, 3, 5)))
                   from second in use(static () => new Point(new Point3d(7, 11, 13)))
                   let standing = doc.Objects.AddPoint(Point3d.Origin)
                   from edited in Definitions.Add(doc, new DefinitionMetadata("Edited"), Point3d.Origin, [new GeometryPair(first, None)])
                   from deleted in Definitions.Add(doc, new DefinitionMetadata("Deleted"), Point3d.Origin, [new GeometryPair(first, None)])
                   let former = Seq(Member(edited), Member(deleted)).Strict()
                   from reshaped in Definitions.ModifyGeometry(doc, edited, [new GeometryPair(second, None)])
                   from removed in Definitions.Remove(doc, deleted, Prune.Delete)
                   from every in ObjectTarget.All.Every(ObjectType.Point).IdList(doc)
                   from inside in new ObjectTarget.All(new ObjectEnumeratorSettings { NormalObjects = false, LockedObjects = false, IdefObjects = true }).Count(doc)
                   from kept in new ObjectTarget.All(new ObjectEnumeratorSettings {
                       NormalObjects = false, LockedObjects = false, IdefObjects = true, DeletedObjects = true,
                   }).IdList(doc)
                   from compared in IO.lift(() => {
                       Assert.Equal<Guid>(Seq(standing, Member(edited)).Order(), every.Order());
                       Assert.Equal(1, inside);
                       Assert.Empty(former.Except(kept));
                   })
                   select unit;
        }));
}
