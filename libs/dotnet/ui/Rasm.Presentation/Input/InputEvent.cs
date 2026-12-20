using System.Numerics;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Typography;
using SkiaSharp;

namespace Rasm.Presentation.Input;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Stylus(Fraction Pressure, Vector2 Tilt, bool Eraser);

[SmartEnum]
public sealed partial class PointerButton {
    public static readonly PointerButton Primary = new(Touches.Press);
    public static readonly PointerButton Secondary = new(Touches.Menu);
    public static readonly PointerButton Auxiliary = new(Touches.Press);

    public Touches Takes { get; }
}

public closed record Target {
    public sealed record Focused : Target;

    public sealed record At(SKPoint Point) : Target;

    public sealed record Element(Key Id) : Target;

    public sealed record Surface : Target;
}

public closed record InputEvent {
    public KeyModifiers Modifiers { get; init; }

    public sealed record Pointer(EditPhase Phase, SKPoint At, PointerButton Button, int Clicks) : InputEvent {
        public Option<Stylus> Stylus { get; init; }
    }

    public sealed record Hover(Option<SKPoint> At) : InputEvent;

    public sealed record Scroll(EditPhase Phase, SKPoint At, Vector2 Delta) : InputEvent {
        public bool Coasting { get; init; }
        public bool Precise { get; init; }
        public bool IsDirectionInvertedFromDevice { get; init; }
    }

    public sealed record Magnify(EditPhase Phase, SKPoint At, float Amount) : InputEvent;

    public sealed record Rotate(EditPhase Phase, SKPoint At, float Radians) : InputEvent;

    public sealed record Pressed(KeyName Key) : InputEvent {
        public bool Repeated { get; init; }
    }

    public sealed record Released(KeyName Key) : InputEvent;

    public sealed record Composed(TextSelection Marked) : InputEvent {
        public Composed(string marked, int caret) : this(new TextSelection(marked, caret, caret)) { }

        public Option<(int Start, int End)> Replaced { get; init; }
        public Option<Key> Field { get; init; }
        public Option<int> Revision { get; init; }
        public Seq<ImeClause> Clauses { get; init; }
        public Option<CaretAffinity> Affinity { get; init; }
    }

    public sealed record Inserted(string Text) : InputEvent {
        public Option<(int Start, int End)> Replaced { get; init; }
        public Option<Key> Field { get; init; }
        public Option<int> Revision { get; init; }
        public bool Unmark { get; init; }
    }

    public sealed record Unfocused : InputEvent;

    public sealed record FocusRequested(Key Element) : InputEvent;

    public sealed record SelectText(Key Element, int Start, int End) : InputEvent;

    public sealed record ScrollPosition(Key Element, Fraction Position) : InputEvent;

    public sealed record Assign(Key Element, double Value) : InputEvent {
        public Assign(Key element, string text) : this(element, double.NaN) => Text = Some(text);

        public Option<string> Text { get; init; }
    }

    public sealed record Drop(EditPhase Phase, SKPoint At, Transfer Transfer) : InputEvent;

    public sealed record Perform(Act Act, Target Target) : InputEvent;

    public sealed record Pasted(Transfer Transfer) : InputEvent;

    public sealed record Picked(Key Field, Option<string> Path) : InputEvent;
}

public sealed record TextCaret(SKRect Primary, Option<SKRect> Secondary, int Line, bool IsRtl, float Baseline);

public sealed record TextPointHit(int Offset, bool Trailing, CaretAffinity Affinity, int Line, bool IsInside);

public sealed record TextGeometry {
    public required Func<int, int, Seq<SKRect>> SelectionRects { get; init; }
    public required Func<int, int, SKRect> FirstVisualLine { get; init; }
    public required Func<int, CaretAffinity, TextCaret> CaretAt { get; init; }
    public required Func<SKPoint, TextPointHit> HitTest { get; init; }
    public required Func<SKPoint, Option<int>> CharacterIndexAt { get; init; }
    public required Func<int, (int Start, int End)> LineRange { get; init; }
    public required Func<int, (int Start, int End)> WordRange { get; init; }
}

public sealed record TextSession(Key Pane, Key Field, TextSelection Selection, TextRules Rules) {
    public required Func<int, int, SKRect> Bounds { get; init; }
    public int Revision { get; init; }
    public Option<TextGeometry> Geometry { get; init; }
    public bool ReadOnly { get; init; }
    public bool CanUndo { get; init; }
    public bool CanRedo { get; init; }
    public Option<Error> Refused { get; init; }
    internal Option<TextEditorState> Editor { get; init; }
    internal IO<Unit> Cancelled { get; init; } = unitIO;
    internal IO<Unit> Settled { get; init; } = unitIO;
    internal bool PreserveOnBlur { get; init; }
}

[SmartEnum]
internal sealed partial class Granularity {
    public static readonly Granularity Step = new(static (step, _) => Some(step));
    public static readonly Granularity Page = new(static (_, page) => Some(page));
    public static readonly Granularity End = new(static (_, _) => Option<float>.None);

    [UseDelegateFromConstructor]
    internal partial Option<float> Distance(float step, float page);
}

internal sealed record Bearing(PhysicalAxis Along, int Sign, Granularity Granularity);

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public sealed partial class Act {
    public static readonly Act Press = new(None, offered: true, activates: true, [Chord(ConsoleKey.Spacebar)]);
    public static readonly Act Confirm = new(None, offered: true, activates: true, [Chord(ConsoleKey.Enter)]);
    public static readonly Act Cancel = new(None, offered: true, activates: false, [Chord(ConsoleKey.Escape)]);
    public static readonly Act ShowMenu = new(None, offered: true, activates: false, []);
    public static readonly Act ScrollToVisible = new(None, offered: false, activates: false, []);
    public static readonly Act Increment = new(None, offered: true, activates: false, []);
    public static readonly Act Decrement = new(None, offered: true, activates: false, []);
    public static readonly Act Reset = new(None, offered: true, activates: false, []);
    public static readonly Act Delete = new(None, offered: true, activates: false, [Chord(ConsoleKey.Delete), Chord(ConsoleKey.Backspace)]);
    public static readonly Act Copy = new(None, offered: true, activates: false, [Chord('c', KeyModifiers.Primary)]);
    public static readonly Act Cut = new(None, offered: true, activates: false, [Chord('x', KeyModifiers.Primary)]);
    public static readonly Act Paste = new(None, offered: true, activates: false, [Chord('v', KeyModifiers.Primary)]);
    public static readonly Act Next = new(None, offered: false, activates: false, [Chord(ConsoleKey.Tab)]);
    public static readonly Act Previous = new(None, offered: false, activates: false, [Chord(ConsoleKey.Tab, KeyModifiers.Shift)]);
    public static readonly Act SelectAll = new(None, offered: false, activates: false, [Chord('a', KeyModifiers.Primary)]);
    public static readonly Act Left = new(PhysicalAxis.Horizontal, -1, Granularity.Step, Chord(ConsoleKey.LeftArrow));
    public static readonly Act Right = new(PhysicalAxis.Horizontal, 1, Granularity.Step, Chord(ConsoleKey.RightArrow));
    public static readonly Act Up = new(PhysicalAxis.Vertical, -1, Granularity.Step, Chord(ConsoleKey.UpArrow));
    public static readonly Act Down = new(PhysicalAxis.Vertical, 1, Granularity.Step, Chord(ConsoleKey.DownArrow));
    public static readonly Act PageUp = new(PhysicalAxis.Vertical, -1, Granularity.Page, Chord(ConsoleKey.PageUp));
    public static readonly Act PageDown = new(PhysicalAxis.Vertical, 1, Granularity.Page, Chord(ConsoleKey.PageDown));
    public static readonly Act Home = new(PhysicalAxis.Horizontal, -1, Granularity.End, Chord(ConsoleKey.Home));
    public static readonly Act End = new(PhysicalAxis.Horizontal, 1, Granularity.End, Chord(ConsoleKey.End));
    public static readonly Act Top = new(PhysicalAxis.Vertical, -1, Granularity.End, Chord(ConsoleKey.Home, KeyModifiers.Primary));
    public static readonly Act Bottom = new(PhysicalAxis.Vertical, 1, Granularity.End, Chord(ConsoleKey.End, KeyModifiers.Primary));

    private Act(PhysicalAxis along, int sign, Granularity granularity, (KeyName Key, KeyModifiers Modifiers) chord)
        : this(Some(new Bearing(along, sign, granularity)), offered: false, activates: false, [chord]) { }

    internal Option<Bearing> Toward { get; }
    internal bool Offered { get; }
    internal bool Activates { get; }
    private readonly Seq<(KeyName Key, KeyModifiers Modifiers)> _keys;

    private static readonly Lazy<HashMap<KeyName, Seq<(KeyModifiers Modifiers, Act Act)>>> s_bindings = new(static () =>
        toHashMap(toSeq(Items).Bind(static act => act._keys.Map(chord => (chord.Key, chord.Modifiers, Act: act)))
            .GroupBy(static chord => chord.Key)
            .Select(static group => (group.Key, toSeq(group.OrderByDescending(static chord => int.PopCount((int)chord.Modifiers))
                .Select(static chord => (chord.Modifiers, chord.Act))).Strict()))));

    public static Option<Act> Of(KeyName key, KeyModifiers modifiers)
        => s_bindings.Value.Find(Shortcut.Canonical(key))
            .Bind(chords => chords.Find(chord => modifiers.HasFlag(chord.Modifiers)))
            .Map(static chord => chord.Act);

    private static (KeyName Key, KeyModifiers Modifiers) Chord(KeyName key, KeyModifiers held = KeyModifiers.None) => (Shortcut.Canonical(key), held);
}
