using Taraz.Rhino.Documents;
using Xunit;

namespace Taraz.Tests.Rhino.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ForeignTableIndexTests : RhinoRuleTest<ForeignTableIndexRule> {
    [Fact]
    public Task ATableAliasDoesNotTransferAnIndexBetweenDocuments()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.DocObjects;
        using Rhino.DocObjects.Tables;
        using Rhino.Geometry;

        internal static class Indexes {
            internal static Guid Placed() {
                using RhinoDoc source = RhinoDoc.CreateHeadless(null);
                using RhinoDoc target = RhinoDoc.CreateHeadless(null);
                int index = source.InstanceDefinitions.Find("Frame").Index;
                ObjectTable objects = target.Objects;
                return {|#0:objects.AddInstanceObject(index, Transform.Identity)|};
            }

            internal static bool Current(RhinoDoc source, RhinoDoc target)
                => source.RuntimeSerialNumber == target.RuntimeSerialNumber || {|#1:target.Layers.SetCurrentLayerIndex(source.Layers.CurrentLayerIndex, true)|};

            internal static void Moved(RhinoDoc source, RhinoDoc target, Guid id) {
                ObjectAttributes attributes = target.Objects.FindId(id).Attributes;
                {|#2:attributes.LayerIndex|} = source.Layers.FindByFullPath("Walls", -1);
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("ObjectTable.AddInstanceObject", "InstanceDefinition.Index"),
        Diagnostic().WithLocation(1).WithArguments("LayerTable.SetCurrentLayerIndex", "LayerTable.CurrentLayerIndex"),
        Diagnostic().WithLocation(2).WithArguments("ObjectAttributes.LayerIndex", "LayerTable.FindByFullPath"));

    [Fact]
    public Task EqualityOfDocumentSerialsOrLookupInTheTargetMakesAnIndexLocal()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.DocObjects;
        using Rhino.Geometry;

        internal static class Indexes {
            internal static Guid Aliased(RhinoDoc document) {
                RhinoDoc alias = document;
                return alias.Objects.AddInstanceObject(document.InstanceDefinitions.Find("Frame").Index, Transform.Identity);
            }

            internal static Guid Resolved(RhinoDoc source, RhinoDoc target) {
                InstanceDefinition definition = source.InstanceDefinitions.Find("Frame");
                return target.Objects.AddInstanceObject(target.InstanceDefinitions.Find(definition.Id, true).Index, Transform.Identity);
            }

            internal static bool Proven(RhinoDoc source, RhinoDoc target)
                => target.RuntimeSerialNumber == source.RuntimeSerialNumber && target.Layers.SetCurrentLayerIndex(source.Layers.CurrentLayerIndex, true);

            internal static Guid Unknown(RhinoDoc source, RhinoDoc target, InstanceDefinition supplied)
                => target.Objects.AddInstanceObject((source.InstanceDefinitions.Find("Frame") ?? supplied).Index, Transform.Identity);
        }
        """);

    [Fact]
    public Task AnIdentityGuardOnTwoDocumentsCannotProtectAnIndexFromAThird()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.DocObjects;

        internal static class Styles {
            internal static void Copy(RhinoDoc source, RhinoDoc target, RhinoDoc third, Guid id) {
                if (!ReferenceEquals(source, target)) return;
                ObjectAttributes row = target.Objects.FindId(id).Attributes;
                row.MaterialIndex = source.Materials.CurrentMaterialIndex;
                {|TRH0202:row.LinetypeIndex|} = third.Linetypes.CurrentLinetypeIndex;
                {|TRH0202:target.DimStyles.SetCurrent(third.DimStyles.CurrentIndex, true)|};
            }
        }
        """);

    [Fact]
    public Task AFileTableIndexStaysWithTheFileThatAssignedIt()
        => VerifySourceAsync("""
            using Rhino.FileIO;
            using Rhino.DocObjects;

            internal static class Palette {
                internal static void Apply(File3dm source, File3dm target, Material material) {
                    var materials = source.AllMaterials;
                    var index = materials.AddMaterial(material);
                    _ = {|TRH0202:target.AllMaterials.FindIndex(index)|};
                    _ = materials.FindIndex(index);
                    if (ReferenceEquals(source, target)) _ = target.AllMaterials.FindIndex(index);
                    _ = target.AllMaterials.FindId(material.Id)?.Index;
                }
            }
            """);
}
