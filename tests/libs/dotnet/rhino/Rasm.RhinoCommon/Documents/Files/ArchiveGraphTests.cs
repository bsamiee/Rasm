using Rasm.RhinoCommon.Documents.Files;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ArchiveGraphTests {
    [Fact]
    public async Task AMaterialIndexCountsOnlyWhereTheObjectStatesItAndNeverNamesTheLayerOfThatIndex() {
        using File3dm model = new();
        using Material applied = new() { Name = "Facade" };
        using Material obsolete = new() { Name = "Discarded override" };
        model.AllMaterials.Add(applied);
        model.AllMaterials.Add(obsolete);
        Material[] materials = [.. model.AllMaterials];
        using Layer facade = new() { Name = "Wall", RenderMaterialIndex = materials[0].Index };
        using Layer joints = new() { Name = "Joints" };
        using Layer openings = new() { Name = "Openings" };
        model.AllLayers.Add(facade);
        model.AllLayers.Add(joints);
        model.AllLayers.Add(openings);
        Layer[] layers = [.. model.AllLayers];
        using ObjectAttributes inherited = new() { LayerIndex = layers[0].Index, MaterialIndex = materials[1].Index, MaterialSource = ObjectMaterialSource.MaterialFromLayer };
        using ObjectAttributes own = new() { LayerIndex = layers[1].Index };
        model.Objects.AddPoint(Point3d.Origin, inherited);
        Guid stated = model.Objects.AddPoint(Point3d.Origin, own);
        ObjectAttributes broken = Assert.Single(model.Objects, row => row.Id == stated).Attributes;
        (broken.MaterialSource, broken.MaterialIndex) = (ObjectMaterialSource.MaterialFromObject, layers[2].Index);

        ArchiveGraph graph = await RhinoHost.RunAsync(ArchiveGraph.Of(model).OnMainThread);

        Assert.Equal([materials[1].Id], graph.Unreferenced.Filter(static row => row.Type is ModelComponentType.Material).Map(static row => row.Id));
        Assert.Equal([(layers[0].Id, RelationKind.LayerMaterial, materials[0].Id)],
            graph.Components.Edges.Where(static edge => edge.Target.Type is ModelComponentType.Material).Select(static edge => (edge.Source.Id, edge.Kind, edge.Target.Id)));
        Assert.Equal(new DanglingLink(stated, RelationKind.UsesMaterial, layers[2].Index), Assert.Single(graph.Dangling, link => link.Source == stated));
        ComponentRelation placed = Assert.Single(graph.Components.Edges, edge => edge.Source.Id == stated);
        Assert.Equal((RelationKind.OnLayer, layers[1].Id), (placed.Kind, placed.Target.Id));
    }

    [Fact]
    public async Task ARendererUsesBothMaterialIdsOnlyWhenAssignedByTheObject() {
        using File3dm model = new();
        using Material front = new() { Name = "Outside" };
        using Material back = new() { Name = "Lining" };
        model.AllMaterials.Add(front);
        model.AllMaterials.Add(back);
        Guid[] faces = [.. model.AllMaterials.Select(static material => material.Id)];
        using ObjectAttributes attributes = new() { MaterialSource = ObjectMaterialSource.MaterialFromLayer };
        using MaterialRef assigned = attributes.MaterialRefs.Create(new() {
            PlugInId = Guid.NewGuid(), MaterialSource = ObjectMaterialSource.MaterialFromObject,
            FrontFaceMaterialId = faces[0], BackFaceMaterialId = faces[1],
        });
        using MaterialRef inherited = attributes.MaterialRefs.Create(new() {
            PlugInId = Guid.NewGuid(), MaterialSource = ObjectMaterialSource.MaterialFromParent,
            FrontFaceMaterialId = Guid.NewGuid(), BackFaceMaterialId = Guid.NewGuid(),
        });
        attributes.MaterialRefs.Add(assigned.PlugInId, assigned);
        attributes.MaterialRefs.Add(inherited.PlugInId, inherited);
        Guid host = model.Objects.AddPoint(Point3d.Origin, attributes);

        ArchiveGraph graph = await RhinoHost.RunAsync(ArchiveGraph.Of(model).OnMainThread);

        Assert.Equal(faces.Order(), graph.Components.Edges.Where(edge => edge.Source.Id == host && edge.Kind == RelationKind.UsesMaterial)
            .Select(static edge => edge.Target.Id).Order());
        Assert.DoesNotContain(graph.Dangling, static link => link.Kind == RelationKind.UsesMaterial);
        Assert.DoesNotContain(graph.Unreferenced, static row => row.Type is ModelComponentType.Material);
    }

    [Fact]
    public async Task ABlockOneLeaderDrawsAsItsOwnArrowIsUsed() {
        using File3dm model = new();
        using Point tip = new(Point3d.Origin);
        using DimensionStyle notes = new() { Name = "Notes" };
        model.AllDimStyles.Add(notes);
        _ = model.AllInstanceDefinitions.Add("Arrow", "", Point3d.Origin, [tip]);
        Guid arrow = Assert.Single(model.AllInstanceDefinitions).Id;
        using Leader leader = Leader.Create("Note", Plane.WorldXY, Assert.Single(model.AllDimStyles, style => string.Equals(style.Name, notes.Name, StringComparison.Ordinal)),
            [Point3d.Origin, new Point3d(5, 5, 0), new Point3d(9, 5, 0)]);
        (leader.LeaderArrowType, leader.LeaderArrowBlockId) = (DimensionStyle.ArrowType.UserBlock, arrow);
        Guid note = model.Objects.AddLeader(leader);

        ArchiveGraph graph = await RhinoHost.RunAsync(ArchiveGraph.Of(model).OnMainThread);

        Assert.Equal(arrow, Assert.Single(graph.Components.Edges, edge => edge.Source.Id == note && edge.Kind == RelationKind.LeaderArrow).Target.Id);
        Assert.DoesNotContain(graph.Unreferenced, row => row.Id == arrow);
    }
}
