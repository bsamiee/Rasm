using System.Runtime.Versioning;
using MaterialStudio.Editing;
using MaterialStudio.Library;
using Rasm.RhinoCommon.Documents.Events;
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
        Registered = DesignMaterial.Registered(TimeProvider.System, OperatingSystem.IsMacOS() ? Some(Metal) : None),
        Commands = [StudioPanel.Command],
        Load = [SavedDesigns.Load, Building.Load, DocumentEvents.Each(static doc => UnfoldedPlacement.Follow(doc, "Lay the New Faces"))],
        Toolbars = new RuiFile { Toolbars = [new ToolbarDefinition(StudioPanel.Command.Presentation, [[StudioPanel.Command.Item()]])] },
    };

    [SupportedOSPlatform("macos")]
    private static DesignForming Metal => new MetalDesignForming(TimeProvider.System);
}
