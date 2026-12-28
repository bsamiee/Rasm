using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Toolbars;
using Rhino.PlugIns;

namespace MaterialStudio;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal abstract class MaterialStudioPlugIn : IDefined<PlugInDefinition> {
    public static PlugInDefinition Definition { get; } = new() {
        LoadTime = PlugInLoadTime.AtStartup,
        Logger = PlugInTelemetry.Logger(),
        Views = [StudioPanel.Definition],
        Registered = [DesignMaterial.Registered(TimeProvider.System, Some<Func<MaterialFinish, IO<FinishMaps>>>(MaterialForming.Read))],
        Commands = [StudioPanel.Command],
        Toolbars = new RuiFile { Toolbars = [new ToolbarDefinition(StudioPanel.Command.Presentation, [[StudioPanel.Command.Item]])] },
    };
}
