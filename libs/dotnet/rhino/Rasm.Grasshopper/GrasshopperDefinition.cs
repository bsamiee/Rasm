using Grasshopper2;
using Grasshopper2.UI.Icon;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Settings;

namespace Rasm.Grasshopper;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GrasshopperDefinition {
    public Option<IIcon> Icon { get; init; }
    public Option<(string Description, string Agreement)> Licence { get; init; }
    public Option<string> Documentation { get; init; }
    public Seq<GrasshopperTheme> Themes { get; init; }
    public Seq<EditorExtension> Editor { get; init; }
    public Seq<CanvasExtension> Canvas { get; init; }
    public IO<Unit> Loaded { get; init; } = IO.pure(unit);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GrasshopperPreferences {
    public static Preference<T> Setting<T>(Settings.Setting<T> setting) where T : notnull
        => Preference.Of(
            IO.lift(() => setting.Value),
            value => IO.lift(() => ignore(setting.Value = value)),
            Some(HostEvent.Of<EventArgs>(handler => setting.Changed += handler, handler => setting.Changed -= handler).Signal()));
}
