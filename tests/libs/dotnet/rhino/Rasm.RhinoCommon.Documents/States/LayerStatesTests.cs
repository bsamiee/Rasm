using System.Drawing;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.States;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LayerStatesTests {
    [Theory]
    [InlineData(RestoreLayerProperties.Color, KnownColor.Blue, false)]
    [InlineData(RestoreLayerProperties.Locked, KnownColor.Red, true)]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task SavingTemporaryLayerEditsRestoresTheLayerAndOnlyTheRequestedPropertyCanBeRecalled(RestoreLayerProperties property, KnownColor recalled, bool locks) {
        ((int Color, bool Locked) saved, (int Color, bool Locked) restored) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from layer in Layers.Table.Put(doc, "Survey", [Step.Set(static (Layer row) => row.Color, Color.Red)])
            let index = layer.Index
            let style = new StyleOverride(Layers: HashMap((layer.Id, Seq(
                Step.Set(static (Layer row) => row.Color, Color.Blue), Step.Set(static (Layer row) => row.IsLocked, value: true)))))
            from kept in new LayerState("Coordination") { Style = style }.Save(doc)
            let saved = (doc.Layers[index].Color.ToArgb(), doc.Layers[index].IsLocked)
            from applied in new LayerState("Coordination") { Properties = property }.Restore(doc)
            select (saved, (doc.Layers[index].Color.ToArgb(), doc.Layers[index].IsLocked))));

        Assert.Equal((Color.Red.ToArgb(), false), saved);
        Assert.Equal((Color.FromKnownColor(recalled).ToArgb(), locks), restored);
    }
}
