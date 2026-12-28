using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Objects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ObjectTargetTests {
    [Fact]
    public async Task OverlappingLayerAndTypeFiltersExecuteTheEditOncePerMatchingObject() {
        (Seq<Guid> matching, Seq<Guid> edited, Seq<Guid> hidden) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from attributes in use(doc.CreateDefaultAttributes)
            from other in use(doc.CreateDefaultAttributes)
            from moved in IO.lift(() => { other.LayerIndex = doc.Layers.Add(); })
            let onLayer = doc.Objects.AddLine(Point3d.Origin, new Point3d(1, 0, 0), attributes)
            let both = doc.Objects.AddPoint(Point3d.Origin, attributes)
            let byType = doc.Objects.AddPoint(new Point3d(0, 2, 0), other)
            let outside = doc.Objects.AddLine(Point3d.Origin, new Point3d(0, 0, 3), other)
            from edited in new ObjectTarget.All(
                new ObjectEnumeratorSettings { LayerIndexFilter = attributes.LayerIndex }, new ObjectEnumeratorSettings { ObjectTypeFilter = ObjectType.Point })
                .Each(doc, found => doc.Objects.Hide(found.Id, ignoreLayerMode: false))
            let hidden = Seq(onLayer, both, byType, outside).Filter(id => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false).IsHidden).Strict()
            select (Seq(onLayer, both, byType), edited, hidden)));

        Assert.Equal<Guid>(matching.Order(), edited.Order());
        Assert.Equal<Guid>(matching.Order(), hidden.Order());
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
                   from every in ObjectTarget.All.Every(ObjectType.Point).In(doc)
                   from inside in new ObjectTarget.All(new ObjectEnumeratorSettings { NormalObjects = false, LockedObjects = false, IdefObjects = true }).In(doc)
                   from kept in new ObjectTarget.All(new ObjectEnumeratorSettings {
                       NormalObjects = false, LockedObjects = false, IdefObjects = true, DeletedObjects = true,
                   }).In(doc)
                   from compared in IO.lift(() => {
                       Assert.Equal<Guid>(Seq(standing, Member(edited)).Order(), every.Map(static found => found.Id).Order());
                       Assert.Single(inside);
                       Assert.Empty(former.Except(kept.Map(static found => found.Id)));
                   })
                   select unit;
        }));
}
