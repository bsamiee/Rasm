using System.Runtime.Versioning;
using MaterialStudio.Editing;
using MaterialStudio.Library;
using MaterialStudio.Surfaces;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Materials.Metal;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.Toolbars;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Telemetry;

namespace MaterialStudio;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal abstract class MaterialStudioPlugIn : IDefined<PlugInDefinition> {
    public static PlugInDefinition Definition { get; } = new() {
        Logger = PlugInTelemetry.Logger(),
        Views = [StudioPanel.Definition],
        Registered = DesignMaterial.Registered(TimeProvider.System, OperatingSystem.IsMacOS() ? Some(Metal) : None)
            + (OperatingSystem.IsMacOS() ? Seq(RenderRegistrations.Viewport<FormedView>()) : []),
        Commands = [StudioPanel.Command],
        Startup = OperatingSystem.IsMacOS() ? [DisplayModes.Declared(IO.pure(Seq(FormedView.Mode)))] : [],
        Stored = [Building.Stored],
        Load = [SavedDesigns.Load, Building.Load, DocumentEvents.Each(static doc => UnfoldedPlacement.Follow(doc, "Lay the New Faces"))],
        Toolbars = new RuiFile { Toolbars = [new ToolbarDefinition(StudioPanel.Command.Presentation, [[StudioPanel.Command.Item()]])] },
    };

    [SupportedOSPlatform("macos")]
    private static DesignForming Metal => new MetalDesignForming(TimeProvider.System);
}
