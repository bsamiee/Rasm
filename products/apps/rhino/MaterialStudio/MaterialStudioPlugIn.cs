using MaterialStudio.Editing;
using MaterialStudio.Library;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Toolbars;

namespace MaterialStudio;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal abstract class MaterialStudioPlugIn : IDefined<PlugInDefinition> {
    public static PlugInDefinition Definition { get; } = new() {
        Logger = PlugInTelemetry.Logger(),
        Views = [StudioPanel.Definition],
        Registered = [DesignMaterial.Registered(TimeProvider.System, Some<IDesignForming>(new MaterialForming(TimeProvider.System))), FormedMaterial.Registered],
        Commands = [StudioPanel.Command],
        Load = [MaterialGallery.Load, Building.Load],
        Toolbars = new RuiFile { Toolbars = [new ToolbarDefinition(StudioPanel.Command.Presentation, [[StudioPanel.Command.Item()]])] },
    };
}
