using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rhino;

namespace Darkroom.Interface.Materials;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[Guid("b9d2f6a1-3c57-4e0b-8f7a-61c4e5d0a932")]
public sealed class MaterialsPanel(RhinoDoc document) : DefinedPanel<MaterialsPanel>(document), IDefined<HostView.Panel> {
    internal static RhinoInterface<MaterialCatalog> Interface { get; } = MaterialCatalog.Shown(typeof(MaterialsPanel), DarkroomPlugIn.Clock) with {
        Placement = new DockPlacement.Beside(Rhino.UI.PanelIds.Materials),
    };

    public static HostView.Panel Definition { get; } = Interface.Panel;

    internal static CommandDefinition Open { get; } = new("DarkroomMaterials", new CommandInput.Document(static run => Interface.Show(run.Document, expand: true).Map(unit)));
}
