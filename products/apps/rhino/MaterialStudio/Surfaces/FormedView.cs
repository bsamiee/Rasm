using System.Runtime.Versioning;
using Rasm.Editing.Fields;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Materials.Metal;
using Rasm.RhinoCommon.Render.Renderers;
using Rhino.Display;

namespace MaterialStudio.Surfaces;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class FormedView {
    [SupportedOSPlatform("macos27.0")]
    internal abstract class Renderer : IDefined<RenderEngine> {
        internal static DesignForming Forming { get; } = new MetalDesignForming(TimeProvider.System);
        public static RenderEngine Definition { get; } = MetalRenderEngine.Of(new("Formed", "Formed"), TimeProvider.System,
            new(new Guid(0xc8a8be32, 0xa65b, 0x4821, 0xb8, 0xc2, 0x31, 0xae, 0x79, 0xcf, 0x5d, 0xf7)) { RegisterDefaultAttributes = false });

        internal static IO<Unit> Register => DisplayModes.Declared(IO.lift(static () => Seq(Mode)));

        internal static DisplayModeDefinition Mode => new(Definition.Caption.English, DisplayModeDescription.RenderedId) {
            Style = new() { Rendering = new() { Renderer = Definition.Viewport.Map(static viewport => viewport.Id) } },
        };
    }

    [SupportedOSPlatformGuard("macos27.0")]
    internal static bool Available => OperatingSystem.IsMacOSVersionAtLeast(27);

    internal static Row<StudioState> Show { get; } = Row.Run<StudioState>("Show Formed in the View", static state => Session.Product.Bind(product => Available
        ? Fin.Succ(DisplayModes.Of(state.Document, ViewportTarget.Active).Write(DisplayModes.Id(product, Renderer.Mode)))
        : Fault.Of(RhinoReason.Unsupported, nameof(FormedView)))) with {
        Shown = static _ => Available,
        Help = "Draws the active view as its materials are formed, under the sun, sky and lamps of the model. "
            + "Rhino sets the sky, reflections and background separately.",
    };
}
