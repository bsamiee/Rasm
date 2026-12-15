using Rasm.UI.Styling;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Toast(string Text) {
    public Option<Hue> Hue { get; init; }
    public Option<Progress> Progress { get; init; }
    public Option<(string Name, IO<Unit> Run)> Action { get; init; }
}
