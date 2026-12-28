using System.Drawing;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.States;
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
    public async Task SavingTemporaryLayerEditsRestoresTheLayerAndOnlyTheRequestedPropertyCanBeRecalled(
        RestoreLayerProperties property, KnownColor expected, bool expectedLock) {
        const string name = "Coordination";
        (int prior, bool priorLock, int restored, bool locked) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from layer in use(static () => new Layer { Name = "Survey", Color = Color.Red })
            from index in IO.lift(() => doc.Layers.Add(layer))
            let style = new StyleOverride(Layers: HashMap((doc.Layers[index].Id, Seq(
                Step.Set(static (Layer row) => row.Color, Color.Blue),
                Step.Set(static (Layer row) => row.IsLocked, value: true)))))
            from saved in new LayerState(name) { Style = style }.Save(doc)
            let before = (doc.Layers[index].Color, doc.Layers[index].IsLocked)
            from applied in new LayerState(name) { Properties = property }.Restore(doc)
            select (before.Color.ToArgb(), before.IsLocked, doc.Layers[index].Color.ToArgb(), doc.Layers[index].IsLocked)));

        Assert.Equal((Color.Red.ToArgb(), false), (prior, priorLock));
        Assert.Equal((Color.FromKnownColor(expected).ToArgb(), expectedLock), (restored, locked));
    }
}
