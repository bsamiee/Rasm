using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Files;

public sealed class ArchiveGraphsTests {
    [Fact]
    public async Task AnInheritedMaterialIndexCannotKeepAnUnusedMaterialAlive() {
        using File3dm model = new();
        using Material applied = new() { Name = "Facade" };
        using Material obsolete = new() { Name = "Discarded override" };
        model.AllMaterials.Add(applied);
        model.AllMaterials.Add(obsolete);
        Material[] materials = [.. model.AllMaterials];
        Material active = materials[0];
        Material stale = materials[1];
        using Layer layer = new() { Name = "Wall", RenderMaterialIndex = active.Index };
        model.AllLayers.Add(layer);
        Layer wall = Assert.Single(model.AllLayers);
        using ObjectAttributes inherited = new() {
            LayerIndex = wall.Index,
            MaterialIndex = stale.Index,
            MaterialSource = ObjectMaterialSource.MaterialFromLayer,
        };
        Guid marker = model.Objects.AddPoint(Point3d.Origin, inherited);

        ArchiveGraph graph = await RhinoHost.RunAsync(ArchiveGraph.Of(model).OnMainThread);

        Assert.Contains(graph.Unreferenced, row => row.Id == stale.Id);
        Assert.DoesNotContain(graph.Unreferenced, row => row.Id == active.Id);
        Assert.DoesNotContain(graph.Components.Edges, edge => edge.Source.Id == marker && edge.Kind == RelationKind.UsesMaterial);
        Assert.Equal(active.Id, Assert.Single(graph.Components.Edges, edge => edge.Source.Id == wall.Id && edge.Kind == RelationKind.LayerMaterial).Target.Id);
    }

    [Fact]
    public async Task MissingMaterialReferenceDoesNotResolveToLayerWithTheSameIndex() {
        using File3dm model = new();
        using Layer layer = new() { Name = "Only layer" };
        model.AllLayers.Add(layer);
        int index = Assert.Single(model.AllLayers).Index;
        using ObjectAttributes attributes = new() { LayerIndex = index };
        Guid id = model.Objects.AddPoint(Point3d.Origin, attributes);
        File3dmObject point = Assert.Single(model.Objects);
        point.Attributes.MaterialSource = ObjectMaterialSource.MaterialFromObject;
        point.Attributes.MaterialIndex = index;

        ArchiveGraph graph = await RhinoHost.RunAsync(ArchiveGraph.Of(model).OnMainThread);

        Assert.Equal(new DanglingLink(id, RelationKind.UsesMaterial, Left<int, Guid>(index)), Assert.Single(graph.Dangling, link => link.Source == id));
        Assert.Equal(RelationKind.OnLayer, Assert.Single(graph.Components.Edges, edge => edge.Source.Id == id).Kind);
    }

    [Fact]
    public async Task RemovingOneOfTwoObjectsUnlinksOnlyThatObjectFromTheirSharedLayer() {
        using File3dm model = new();
        using Layer layer = new() { Name = "Marks" };
        model.AllLayers.Add(layer);
        Layer stored = Assert.Single(model.AllLayers);
        using ObjectAttributes attributes = new() { LayerIndex = stored.Index };
        Guid first = model.Objects.AddPoint(Point3d.Origin, attributes);
        Guid second = model.Objects.AddPoint(new Point3d(8, 2, 3), attributes);
        ArchiveGraph before = await RhinoHost.RunAsync(ArchiveGraph.Of(model).OnMainThread);
        Assert.True(model.Objects.Delete(first));
        ArchiveGraph after = await RhinoHost.RunAsync(ArchiveGraph.Of(model).OnMainThread);

        ArchiveDiff diff = after.Since(before);

        Assert.Equal(first, Assert.Single(diff.Removed).Id);
        ComponentRelation link = Assert.Single(diff.Unlinked);
        Assert.Equal((first, RelationKind.OnLayer, stored.Id), (link.Source.Id, link.Kind, link.Target.Id));
        Assert.Empty(diff.Added);
        Assert.Empty(diff.Linked);
        Assert.Contains(after.Components.Edges, edge => edge.Source.Id == second && edge.Target.Id == stored.Id);
        Assert.DoesNotContain(after.Unreferenced, row => row.Id == stored.Id);
    }
}
