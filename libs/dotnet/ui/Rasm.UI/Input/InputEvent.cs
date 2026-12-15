using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Parts;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Input;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct Stylus(Fraction Pressure, Vector2 Tilt, bool Eraser);

public readonly record struct PointerSample(SKPoint At) {
    public Option<Stylus> Stylus { get; init; }
}

[SmartEnum]
public sealed partial class PointerButton {
    public static readonly PointerButton Primary = new(), Secondary = new(), Auxiliary = new();
}

public closed record Target {
    public sealed record Focused : Target;

    public sealed record At(SKPoint Point) : Target;

    public sealed record Element(Key Id) : Target;

    public sealed record Surface : Target;
}

public closed record InputEvent {
    public KeyModifiers Modifiers { get; init; }

    public sealed record Pointer(EditPhase Phase, PointerSample Sample, PointerButton Button, int Clicks) : InputEvent;

    public sealed record Hover(Option<SKPoint> At) : InputEvent;

    public sealed record Scroll(EditPhase Phase, SKPoint At, Vector2 Delta) : InputEvent {
        public bool Coasting { get; init; }
        public bool Precise { get; init; }
    }

    public sealed record Magnify(EditPhase Phase, SKPoint At, float Amount) : InputEvent;

    public sealed record Rotate(EditPhase Phase, SKPoint At, float Radians) : InputEvent;

    public sealed record Pressed(KeyName Key) : InputEvent {
        public bool Repeated { get; init; }
    }

    public sealed record Released(KeyName Key) : InputEvent;

    public sealed record Composed(string Marked, int Caret) : InputEvent;

    public sealed record Inserted(string Text) : InputEvent {
        public Option<(int Start, int End)> Replaced { get; init; }
    }

    public sealed record Unfocused : InputEvent;

    public sealed record Drop(EditPhase Phase, SKPoint At, Transfer Transfer) : InputEvent;

    public sealed record Perform(Act Act, Target Target) : InputEvent;

    public sealed record Pasted(Transfer Transfer) : InputEvent;

    public sealed record Picked(Key Field, Option<string> Path) : InputEvent;
}

public sealed record TextSession(Key Pane, Key Field, TextSelection Selection, TextRules Rules) {
    public required Func<int, int, SKRect> Bounds { get; init; }
}
