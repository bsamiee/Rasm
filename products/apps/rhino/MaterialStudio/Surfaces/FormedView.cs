using Rasm.Editing.Fields;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Render.Renderers;
using Rasm.RhinoCommon.Viewport;
using Rhino.Display;

namespace MaterialStudio.Surfaces;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal abstract class FormedView : IDefined<RenderEngine> {
    public static RenderEngine Definition { get; } = MetalRenderEngine.Of(new("Formed", "Formed"), TimeProvider.System, new Guid("c8a8be32-a65b-4821-b8c2-31ae79cf5df7"));

    internal static DisplayModeDefinition Mode { get; } = new(Definition.Caption.English, DisplayModeDescription.RenderedId) {
        Style = new() { Rendering = new() { Renderer = Definition.Viewport.Map(static viewport => viewport.Id) } },
    };

    internal static Row<StudioState> Show { get; } = Row.Run<StudioState>("Show Formed in the View", static state => Session.Product
        .Map(product => DisplayModes.Of(state.Document, ViewportTarget.Active).Write(DisplayModes.Id(product, Mode)))) with {
        Shown = static _ => OperatingSystem.IsMacOS(),
        Help = "Draws the active view as its materials are formed, under the sun, sky and lamps of the model. Relief shows as light alone, and outlines stay flat. "
            + "The environment for skylight is also what mirrors show and what stands behind the model.",
    };
}
