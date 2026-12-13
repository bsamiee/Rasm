using Rasm.RhinoCommon.Persistence;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PersistenceArchivesTests {

    // --- [DICTIONARIES]

    private static readonly DictionaryCodec<int> s_codec = new(
        "record", 3,
        static value => {
            ArchivableDictionary encoded = new();
            return ArchivableDictionaries.Set(encoded, "value", value).Map(_ => encoded);
        },
        static held => ArchivableDictionaries.Required<int>(held, "value"),
        Some(new RecordUpgrade<int>(static held => ArchivableDictionaries.Required<int>(held, "old").Map(static value => value * 10), Some("legacy"))));

    [Fact]
    public async Task CurrentWriteStampsVersionAndReplacesLegacyKeyWithoutDisturbingSibling() {
        using Point geometry = new(Point3d.Origin);
        ArchivableDictionary raw = geometry.UserDictionary;
        Assert.True(raw.Set("legacy", new ArchivableDictionary { Version = 2, Name = "legacy" }));
        Assert.True(raw.Set("sibling", "keep"));
        DictionaryOwner owner = DictionaryOwner.Of(IO.pure(geometry));

        await RhinoHost.RunAsync(ArchivableDictionaries.Write(owner, s_codec, 47).OnUiThread());

        Assert.False(raw.ContainsKey("legacy"));
        Assert.True(raw.TryGetString("sibling", out string sibling));
        Assert.Equal("keep", sibling);
        Assert.True(raw.TryGetDictionary("record", out ArchivableDictionary encoded));
        Assert.True(encoded.TryGetInteger("value", out int value));
        Assert.Equal(("record", 3, 47), (encoded.Name, encoded.Version, value));
        Assert.Equal(Some(47), await RhinoHost.RunAsync(ArchivableDictionaries.Read(owner, s_codec).OnUiThread()));
    }

    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(3)]
    [InlineData(4)]
    public void VersionedCodecDistinguishesUnsupportedPastImmediateUpgradeCurrentAndFuture(int version) {
        ArchivableDictionary held = new() { Version = version, Name = "record" };
        Assert.True(held.Set("old", 5));
        Assert.True(held.Set("value", 83));
        StoredRecord<int> decoded = s_codec.FromDictionary(held).ThrowIfFail();

        Assert.Equal(version switch {
            1 => new StoredRecord<int>.Absent(),
            2 => new StoredRecord<int>.Decoded(50),
            3 => new StoredRecord<int>.Decoded(83),
            4 => new StoredRecord<int>.Newer(held),
            _ => throw new ArgumentOutOfRangeException(nameof(version)),
        }, decoded);
    }

    [Fact]
    public async Task FutureRecordCannotBeOverwrittenAndRetainsOpaquePayload() {
        using Point geometry = new(Point3d.Origin);
        ArchivableDictionary future = new() { Version = 4, Name = "record" };
        Assert.True(future.Set("unrecognized", "future-field"));
        Assert.True(geometry.UserDictionary.Set("record", future));
        DictionaryOwner owner = DictionaryOwner.Of(IO.pure(geometry));

        Assert.Equal(Option<int>.None, await RhinoHost.RunAsync(ArchivableDictionaries.Read(owner, s_codec).OnUiThread()));
        await Expect.FailReasonAsync(ArchivableDictionaries.Write(owner, s_codec, 18).OnUiThread(), RhinoReason.Unreadable);

        Assert.True(geometry.UserDictionary.TryGetDictionary("record", out ArchivableDictionary retained));
        Assert.Equal(4, retained.Version);
        Assert.True(retained.TryGetString("unrecognized", out string unknown));
        Assert.Equal("future-field", unknown);
        Assert.False(retained.ContainsKey("value"));
    }

    [Fact]
    public void ExistingWrongTypedDictionaryFieldIsNotInterpretedAsAbsent() {
        ArchivableDictionary held = new() { Version = 3 };
        Assert.True(held.Set("value", "47"));
        Expect.FailedReason(s_codec.FromDictionary(held), RhinoReason.Mismatched);
        Assert.True(ArchivableDictionaries.Find<int>(held, "missing").ThrowIfFail().IsNone);
    }

    // --- [ARCHIVES]

    [Fact]
    public async Task GraphResolvesEveryRelationshipAgainstItsOwnComponentTable() {
        using File3dm model = new();
        using Material material = new() { Name = "Surface" };
        using Linetype linetype = new() { Name = "Dashed" };
        Assert.True(linetype.SetSegments([2d, -3d]));
        model.AllMaterials.Add(material);
        model.AllLinetypes.Add(linetype);
        Material storedMaterial = Assert.Single(model.AllMaterials);
        Linetype storedLinetype = Assert.Single(model.AllLinetypes);
        using Layer parent = new() { Name = "Parent" };
        model.AllLayers.Add(parent);
        Layer storedParent = Assert.Single(model.AllLayers);
        using Layer child = new() {
            Name = "Child", ParentLayerId = storedParent.Id, RenderMaterialIndex = storedMaterial.Index, LinetypeIndex = storedLinetype.Index,
        };
        model.AllLayers.Add(child);
        Layer storedChild = model.AllLayers.Single(static row => row.Name is "Child");
        int groupIndex = model.AllGroups.AddGroup();
        Group group = model.AllGroups.FindIndex(groupIndex);
        using HatchPattern pattern = new(HatchPattern.Defaults.Solid) { Name = "Fill" };
        model.AllHatchPatterns.Add(pattern);
        HatchPattern storedPattern = Assert.Single(model.AllHatchPatterns);
        using DimensionStyle style = new() { Name = "Labels" };
        model.AllDimStyles.Add(style);
        DimensionStyle storedStyle = Assert.Single(model.AllDimStyles);
        using ObjectAttributes attributes = new() {
            LayerIndex = storedChild.Index,
            MaterialSource = ObjectMaterialSource.MaterialFromObject, MaterialIndex = storedMaterial.Index,
            LinetypeSource = ObjectLinetypeSource.LinetypeFromObject, LinetypeIndex = storedLinetype.Index,
        };
        attributes.AddToGroup(groupIndex);
        Guid point = model.Objects.AddPoint(new Point3d(1, 2, 3), attributes);
        using ObjectAttributes byLayer = new() {
            LayerIndex = storedChild.Index,
            MaterialSource = ObjectMaterialSource.MaterialFromLayer, MaterialIndex = storedMaterial.Index,
            LinetypeSource = ObjectLinetypeSource.LinetypeFromLayer, LinetypeIndex = storedLinetype.Index,
        };
        Guid inherited = model.Objects.AddPoint(new Point3d(8, 2, 3), byLayer);
        using Curve boundary = new Circle(Plane.WorldXY, 5d).ToNurbsCurve();
        using Hatch hatch = Assert.Single(Hatch.Create(boundary, storedPattern.Index, 0d, 1d, 0.001d));
        Guid filled = model.Objects.AddHatch(hatch, byLayer);
        using LinearDimension dimension = LinearDimension.Create(AnnotationType.Aligned, storedStyle, Plane.WorldXY, Vector3d.XAxis,
            Point3d.Origin, new Point3d(4, 0, 0), new Point3d(2, 3, 0), 0d);
        Guid measured = model.Objects.AddLinearDimension(dimension, byLayer);
        using Point mark = new(new Point3d(2, 3, 4));
        int blockIndex = model.AllInstanceDefinitions.Add("Block", "description", Point3d.Origin, mark, byLayer);
        InstanceDefinitionGeometry definition = model.AllInstanceDefinitions.FindIndex(blockIndex);
        Guid member = Assert.Single(definition.GetObjectIds());
        Guid placed = model.Objects.AddInstanceObject(blockIndex, Transform.Translation(4d, 5d, 6d), byLayer);
        Assert.DoesNotContain(Guid.Empty, new[] { point, inherited, filled, measured, member, placed });
        Guid[] subjects = [point, inherited, filled, measured, member, placed, storedChild.Id];
        (Guid Source, RelationKind Kind, Guid Target)[] expected = [
            (point, RelationKind.OnLayer, storedChild.Id),
            (point, RelationKind.UsesMaterial, storedMaterial.Id),
            (point, RelationKind.UsesLinetype, storedLinetype.Id),
            (point, RelationKind.InGroup, group.Id),
            (inherited, RelationKind.OnLayer, storedChild.Id),
            (filled, RelationKind.OnLayer, storedChild.Id),
            (filled, RelationKind.UsesHatchPattern, storedPattern.Id),
            (measured, RelationKind.OnLayer, storedChild.Id),
            (measured, RelationKind.UsesDimensionStyle, storedStyle.Id),
            (member, RelationKind.OnLayer, storedChild.Id),
            (member, RelationKind.MemberOf, definition.Id),
            (placed, RelationKind.OnLayer, storedChild.Id),
            (placed, RelationKind.InstanceOf, definition.Id),
            (storedChild.Id, RelationKind.ChildOf, storedParent.Id),
            (storedChild.Id, RelationKind.LayerMaterial, storedMaterial.Id),
            (storedChild.Id, RelationKind.LayerLinetype, storedLinetype.Id),
        ];

        ArchiveGraph graph = await RhinoHost.RunAsync(Archives.Graph(model).OnUiThread());

        Assert.Equal(toHashSet(expected), toHashSet(graph.Components.Edges.Where(edge => subjects.Contains(edge.Source.Id)).Select(static edge => (edge.Source.Id, edge.Kind, edge.Target.Id))));
        Assert.DoesNotContain(graph.Dangling, link => subjects.Contains(link.Source));
        Assert.DoesNotContain(graph.Unreferenced, vertex => expected.Any(edge => edge.Target == vertex.Id));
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
        Assert.Equal(index, point.Attributes.MaterialIndex);
        Assert.Equal(ObjectMaterialSource.MaterialFromObject, point.Attributes.MaterialSource);
        Assert.Empty(model.AllMaterials);

        ArchiveGraph graph = await RhinoHost.RunAsync(Archives.Graph(model).OnUiThread());

        Assert.Equal(new DanglingLink(id, RelationKind.UsesMaterial, Left<int, Guid>(index)), Assert.Single(graph.Dangling, link => link.Source == id));
        Assert.Equal(RelationKind.OnLayer, Assert.Single(graph.Components.Edges, edge => edge.Source.Id == id).Kind);
    }

    [Fact]
    public async Task RemovingAnObjectReportsItsIdentityAndOutgoingLinksWithoutRemovingSharedLayer() {
        using File3dm model = new();
        using Layer layer = new() { Name = "Marks" };
        model.AllLayers.Add(layer);
        Layer stored = Assert.Single(model.AllLayers);
        using ObjectAttributes attributes = new() { LayerIndex = stored.Index };
        Guid first = model.Objects.AddPoint(Point3d.Origin, attributes);
        Guid second = model.Objects.AddPoint(new Point3d(8, 2, 3), attributes);
        ArchiveGraph before = await RhinoHost.RunAsync(Archives.Graph(model).OnUiThread());
        Assert.True(model.Objects.Delete(first));
        ArchiveGraph after = await RhinoHost.RunAsync(Archives.Graph(model).OnUiThread());

        ArchiveDiff diff = ArchiveDiff.Of(before, after);

        Assert.Equal(first, Assert.Single(diff.Removed).Id);
        ComponentRelation link = Assert.Single(diff.Unlinked);
        Assert.Equal((first, RelationKind.OnLayer, stored.Id), (link.Source.Id, link.Kind, link.Target.Id));
        Assert.Empty(diff.Added);
        Assert.Empty(diff.Linked);
        Assert.Contains(after.Components.Edges, edge => edge.Source.Id == second && edge.Target.Id == stored.Id);
        Assert.DoesNotContain(after.Unreferenced, row => row.Id == stored.Id);
        Assert.True(model.Objects.Delete(second));
        Assert.Contains((await RhinoHost.RunAsync(Archives.Graph(model).OnUiThread())).Unreferenced, row => row.Id == stored.Id);
    }
}
