using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ArchiveGraphTests {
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
    public async Task ABlockOneLeaderDrawsAsItsOwnArrowIsUsed() {
        using File3dm model = new();
        using Point tip = new(Point3d.Origin);
        using DimensionStyle notes = new() { Name = "Notes" };
        model.AllDimStyles.Add(notes);
        _ = model.AllInstanceDefinitions.Add("Arrow", "", Point3d.Origin, [tip]);
        Guid arrow = Assert.Single(model.AllInstanceDefinitions).Id;
        using Leader leader = Leader.Create("Note", Plane.WorldXY, Assert.Single(model.AllDimStyles, style => style.Name == notes.Name),
            [Point3d.Origin, new Point3d(5, 5, 0), new Point3d(9, 5, 0)]);
        (leader.LeaderArrowType, leader.LeaderArrowBlockId) = (DimensionStyle.ArrowType.UserBlock, arrow);
        Guid note = model.Objects.AddLeader(leader);

        ArchiveGraph graph = await RhinoHost.RunAsync(ArchiveGraph.Of(model).OnMainThread);

        Assert.Equal(arrow, Assert.Single(graph.Components.Edges, edge => edge.Source.Id == note && edge.Kind == RelationKind.LeaderArrow).Target.Id);
        Assert.DoesNotContain(graph.Unreferenced, row => row.Id == arrow);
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

        Assert.Equal(new DanglingLink(id, RelationKind.UsesMaterial, index), Assert.Single(graph.Dangling, link => link.Source == id));
        Assert.Equal(RelationKind.OnLayer, Assert.Single(graph.Components.Edges, edge => edge.Source.Id == id).Kind);
    }
}
