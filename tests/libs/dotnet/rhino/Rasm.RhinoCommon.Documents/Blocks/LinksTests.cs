#if !WINDOWS
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
#endif
using Rasm.RhinoCommon.Documents.Blocks;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Blocks;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LinksTests
#if !WINDOWS
    (Fixtures fixtures)
#endif
{

    // --- [ARCHIVES]

    [Fact]
    public async Task ALinkWithoutAnArchiveReportsTheMissingDefinition() {
        Guid definition = Guid.NewGuid();
        Fault<RhinoReason> missing = await Expect.FailReasonAsync(Links.Closure(new LinkedModel.Missing(definition)), RhinoReason.Missing);

        Assert.Equal(definition, Assert.IsType<Guid>(missing.Subject));
    }

#if !WINDOWS

    // --- [LAYERS]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task ResettingOneLinkedLayerRestoresItsSourceColorAndLeavesOtherOverridesAlone() {
        string path = await fixtures.PathAsync("elevation.3dm");
        using File3dm file = new();
        using ObjectAttributes steel = new() { LayerIndex = file.AllLayers.AddLayer("Steel", System.Drawing.Color.Red) };
        using ObjectAttributes glass = new() { LayerIndex = file.AllLayers.AddLayer("Glass", System.Drawing.Color.Green) };
        file.Objects.AddPoint(Point3d.Origin, steel);
        file.Objects.AddPoint(new Point3d(1, 2, 3), glass);
        Assert.True(file.Write(path, new File3dmWriteOptions()));

        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Assert.NotNull(doc);
        (int reset, int retained) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from marker in use(static () => new Point(Point3d.Origin))
            let index = doc.InstanceDefinitions.Add("Facade", "", Point3d.Origin, [marker])
            from reference in use(() => FileReference.CreateFromFullPath(path))
            from linked in Calls.Accepted(() => doc.InstanceDefinitions.ModifySourceArchive(index, reference,
                InstanceDefinitionUpdateType.Linked, InstanceDefinitionLayerStyle.Reference, quiet: true))
            from loaded in Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(doc.InstanceDefinitions[index]))
            from placed in Calls.Accepted(() => doc.Objects.AddInstanceObject(index, Transform.Identity) != Guid.Empty)
            let definition = doc.InstanceDefinitions[index].Id
            let first = doc.Layers.Single(static layer => layer.IsReference && string.Equals(layer.Name, "Steel", StringComparison.Ordinal))
            let other = doc.Layers.Single(static layer => layer.IsReference && string.Equals(layer.Name, "Glass", StringComparison.Ordinal))
            from changed in IO.lift(() => {
                first.Color = System.Drawing.Color.Blue;
                other.Color = System.Drawing.Color.Blue;
            })
            from modified in Calls.Accepted(() => doc.Layers.Modify(first, first.Index, quiet: true))
            from second in Calls.Accepted(() => doc.Layers.Modify(other, other.Index, quiet: true))
            from restored in Links.Reset(doc, definition, layers: Some(Seq(first.Id)))
            select (Assert.IsType<Layer>(doc.Layers.FindId(first.Id)).Color.ToArgb(), Assert.IsType<Layer>(doc.Layers.FindId(other.Id)).Color.ToArgb())));

        Assert.Equal((System.Drawing.Color.Red.ToArgb(), System.Drawing.Color.Blue.ToArgb()), (reset, retained));
    }
#endif
}
