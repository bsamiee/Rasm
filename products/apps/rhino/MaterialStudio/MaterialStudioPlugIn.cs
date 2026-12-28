using MaterialStudio.Editing;
using MaterialStudio.Library;
using MaterialStudio.Surfaces;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Materials;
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
        Registered = OperatingSystem.IsMacOS()
            ? DesignMaterial.Registered(TimeProvider.System, Some(FormedView.Renderer.Forming)).Add(RenderRegistrations.Viewport<FormedView.Renderer>())
            : DesignMaterial.Registered(TimeProvider.System),
        Commands = [StudioPanel.Command, Building.ApplyDesign],
        Startup = OperatingSystem.IsMacOS() ? [DisplayModes.Declared(IO.pure(Seq(FormedView.Renderer.Mode)))] : [],
        Stored = [Building.Stored],
        Load = [SavedDesigns.Load, Building.Load, DocumentEvents.Each(static doc => UnfoldedPlacement.Follow(doc, "Lay the New Faces"))],
        Toolbars = new RuiFile { Toolbars = [new ToolbarDefinition(StudioPanel.Command.Presentation, [[StudioPanel.Command.Item()]])] },
    };
}
