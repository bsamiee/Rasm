using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Input;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TextSession(Key Pane, Key Field, TextSelection Selection, TextRules Rules) {
    public required Func<int, int, SKRect> Bounds { get; init; }
}
