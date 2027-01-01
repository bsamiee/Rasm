using MaterialStudio.Editing;
using MaterialStudio.Library;
using MaterialStudio.Surfaces;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.Toolbars;
using Rasm.RhinoCommon.Render;

namespace MaterialStudio;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal abstract class MaterialStudioPlugIn : IDefined<PlugInDefinition> {
    public static PlugInDefinition Definition { get; } = new() {
        Logger = PlugInTelemetry.Logger(),
        Views = [StudioPanel.Definition],
        Registered = FormedView.Available
            ? DesignMaterial.Registered(TimeProvider.System, Some(FormedView.Renderer.Forming), Some<IconResource>(new IconResource.Embedded(typeof(MaterialStudioPlugIn).Assembly, "material.svg"))).Add(RenderRegistrations.Viewport<FormedView.Renderer>())
            : DesignMaterial.Registered(TimeProvider.System, icon: Some<IconResource>(new IconResource.Embedded(typeof(MaterialStudioPlugIn).Assembly, "material.svg"))),
        Commands = [StudioPanel.Command, Building.ApplyDesign],
        Startup = FormedView.Available ? [FormedView.Renderer.Register] : [],
        Stored = [Building.Stored],
        Load = [SavedDesigns.Load, Building.Load, DocumentEvents.Each(static doc => UnfoldedPlacement.Follow(doc, "Lay the New Faces"), coalesce: false)],
        Toolbars = new RuiFile { Toolbars = [new ToolbarDefinition(StudioPanel.Command.Presentation, [[StudioPanel.Command.Item()]])] },
    };
}
