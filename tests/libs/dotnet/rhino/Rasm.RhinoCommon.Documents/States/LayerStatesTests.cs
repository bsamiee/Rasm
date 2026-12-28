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
    public async Task SavingTemporaryLayerEditsRestoresTheLayerAndOnlyTheRequestedPropertyCanBeRecalled(
        RestoreLayerProperties property, KnownColor expected, bool expectedLock) {
        StateName name = StateName.Validated("Coordination").ThrowIfFail();
        LayerStateMask mask = new(property, ModelProperties: true, ViewportProperties: false);
        (int prior, bool priorLock, int restored, bool locked) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from layer in use(static () => new Layer { Name = "Survey", Color = Color.Red })
            from index in IO.lift(() => doc.Layers.Add(layer))
            let address = new ComponentRef<Layer>(doc.Layers[index].Id)
            let state = new LayerState(name) {
                Edits = [(address, [
                    Step.Set<Layer, Color>(static row => row.Color, static (row, value) => row.Color = value, Color.Blue),
                    Step.Set<Layer, bool>(static row => row.IsLocked, static (row, value) => row.IsLocked = value, value: true),
                ])],
            }
            from saved in NamedStates.Apply(doc, [state])
            let before = (doc.Layers[index].Color, doc.Layers[index].IsLocked)
            from applied in NamedStates.Apply(doc, [NamedChange.Restore(new LayerState(name) { Mask = mask })])
            select (before.Color.ToArgb(), before.IsLocked, doc.Layers[index].Color.ToArgb(), doc.Layers[index].IsLocked)));

        Assert.Equal((Color.Red.ToArgb(), false), (prior, priorLock));
        Assert.Equal((Color.FromKnownColor(expected).ToArgb(), expectedLock), (restored, locked));
    }
}
