using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.States;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LayerStatesTests {
    [Fact]
    public async Task SavingTemporaryLayerEditsRestoresTheLiveLayerAndAColorOnlyRestoreLeavesItsLockAlone() {
        StateName name = StateName.Validated("Coordination").ThrowIfFail();
        LayerStateMask color = new(RestoreLayerProperties.Color, ModelProperties: true, ViewportProperties: false);
        (int prior, bool priorLock, int restored, bool locked) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from layer in use(static () => new Layer { Name = "Survey", Color = System.Drawing.Color.Red })
            let index = doc.Layers.Add(layer)
            let address = new ComponentRef<Layer>.ById(doc.Layers[index].Id)
            let state = new LayerState(name) {
                Edits = [(address, [
                    Step.Set<Layer, System.Drawing.Color>(static row => row.Color, static (row, value) => row.Color = value, System.Drawing.Color.Blue),
                    Step.Set<Layer, bool>(static row => row.IsLocked, static (row, value) => row.IsLocked = value, value: true),
                ])],
            }
            from saved in NamedStates.Apply(doc, [state])
            let before = (doc.Layers[index].Color, doc.Layers[index].IsLocked)
            from applied in NamedStates.Apply(doc, [new LayerStateRestore(name, color)])
            select (before.Color.ToArgb(), before.IsLocked, doc.Layers[index].Color.ToArgb(), doc.Layers[index].IsLocked)));

        Assert.Equal((System.Drawing.Color.Red.ToArgb(), false), (prior, priorLock));
        Assert.Equal((System.Drawing.Color.Blue.ToArgb(), false), (restored, locked));
    }
}
