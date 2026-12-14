using System.Numerics;
using Rasm.UI.Automation;
using SkiaSharp;

namespace Rasm.UI.Input;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct Stylus(Fraction Pressure, Vector2 Tilt, bool Eraser);

public readonly record struct PointerSample(SKPoint At) {
    public Option<Stylus> Stylus { get; init; }
}

public readonly record struct KeyModifiers(bool Primary, bool Alternate, bool Shift) {
    public static KeyModifiers Unmodified { get; } = new(Primary: false, Alternate: false, Shift: false);
}

public sealed record Shortcut(ConsoleKey Key, KeyModifiers Modifiers) {
    private static readonly HashMap<ConsoleKey, (string Symbol, string Name)> s_named = HashMap(
        (ConsoleKey.Escape, ("⎋", "Esc")), (ConsoleKey.Tab, ("⇥", "Tab")), (ConsoleKey.Enter, ("↩", "Enter")), (ConsoleKey.Spacebar, ("Space", "Spacebar")),
        (ConsoleKey.Backspace, ("⌫", "Backspace")), (ConsoleKey.Delete, ("⌦", "Del")), (ConsoleKey.Insert, ("⎀", "Insert")), (ConsoleKey.Home, ("↖", "Home")), (ConsoleKey.End, ("↘", "End")),
        (ConsoleKey.PageUp, ("⇞", "Page up")), (ConsoleKey.PageDown, ("⇟", "Page down")), (ConsoleKey.LeftArrow, ("←", "Left arrow")), (ConsoleKey.RightArrow, ("→", "Right arrow")),
        (ConsoleKey.UpArrow, ("↑", "Up arrow")), (ConsoleKey.DownArrow, ("↓", "Down arrow")), (ConsoleKey.OemComma, (",", "Comma")), (ConsoleKey.OemPeriod, (".", "Period")),
        (ConsoleKey.OemMinus, ("-", "Minus sign")), (ConsoleKey.OemPlus, ("=", "=")), (ConsoleKey.Oem1, (";", ";")), (ConsoleKey.Oem2, ("/", "/")), (ConsoleKey.Oem3, ("`", "`")),
        (ConsoleKey.Oem4, ("[", "[")), (ConsoleKey.Oem5, ("\\", "\\")), (ConsoleKey.Oem6, ("]", "]")), (ConsoleKey.Oem7, ("'", "'")));

    internal string Spelled
        => s_named.Find(Key).Map(static named => OperatingSystem.IsMacOS() ? named.Symbol : named.Name)
            .IfNone(() => Key switch { >= ConsoleKey.D0 and <= ConsoleKey.Z => char.ToString((char)Key), _ => Key.ToString() }) switch {
                var key when OperatingSystem.IsMacOS() => (Modifiers.Alternate ? "⌥" : "") + (Modifiers.Shift ? "⇧" : "") + (Modifiers.Primary ? "⌘" : "") + key,
                var key => (Modifiers.Primary ? "Ctrl+" : "") + (Modifiers.Alternate ? "Alt+" : "") + (Modifiers.Shift ? "Shift+" : "") + key,
            };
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

[SmartEnum]
public sealed partial class CursorShape {
    public static readonly CursorShape Default = new();
    public static readonly CursorShape Pointer = new();
    public static readonly CursorShape Text = new();
    public static readonly CursorShape Crosshair = new();
    public static readonly CursorShape Move = new();
    public static readonly CursorShape Grab = new();
    public static readonly CursorShape Grabbing = new();
    public static readonly CursorShape ColumnResize = new();
    public static readonly CursorShape RowResize = new();
    public static readonly CursorShape NotAllowed = new();

    public static CursorShape Resizing(PhysicalAxis along) => along.Map(horizontal: ColumnResize, vertical: RowResize);
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public sealed partial class Act {
    public static readonly Act Press = new(None, offered: true, activates: true);
    public static readonly Act Confirm = new(None, offered: true, activates: true);
    public static readonly Act Cancel = new(None, offered: true, activates: false);
    public static readonly Act ShowMenu = new(None, offered: true, activates: false);
    public static readonly Act ScrollToVisible = new(None, offered: false, activates: false);
    public static readonly Act Increment = new(None, offered: true, activates: false);
    public static readonly Act Decrement = new(None, offered: true, activates: false);
    public static readonly Act Reset = new(None, offered: true, activates: false);
    public static readonly Act Delete = new(None, offered: true, activates: false);
    public static readonly Act Next = new(None, offered: false, activates: false);
    public static readonly Act Previous = new(None, offered: false, activates: false);
    public static readonly Act SelectAll = new(None, offered: false, activates: false);
    public static readonly Act Left = new(PhysicalAxis.Horizontal, -1, Granularity.Step);
    public static readonly Act Right = new(PhysicalAxis.Horizontal, 1, Granularity.Step);
    public static readonly Act Up = new(PhysicalAxis.Vertical, -1, Granularity.Step);
    public static readonly Act Down = new(PhysicalAxis.Vertical, 1, Granularity.Step);
    public static readonly Act PageUp = new(PhysicalAxis.Vertical, -1, Granularity.Page);
    public static readonly Act PageDown = new(PhysicalAxis.Vertical, 1, Granularity.Page);
    public static readonly Act Home = new(PhysicalAxis.Horizontal, -1, Granularity.End);
    public static readonly Act End = new(PhysicalAxis.Horizontal, 1, Granularity.End);
    public static readonly Act Top = new(PhysicalAxis.Vertical, -1, Granularity.End);
    public static readonly Act Bottom = new(PhysicalAxis.Vertical, 1, Granularity.End);

    private Act(PhysicalAxis along, int sign, Granularity granularity) : this(Some(new Bearing(along, sign, granularity)), offered: false, activates: false) { }

    internal Option<Bearing> Toward { get; }
    internal bool Offered { get; }
    internal bool Activates { get; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Target {
    public sealed record Focused : Target;

    public sealed record At(SKPoint Point) : Target;

    public sealed record Element(Seq<Key> Id) : Target;

    public sealed record Surface : Target;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record InputEvent {
    public KeyModifiers Modifiers { get; init; } = KeyModifiers.Unmodified;

    public sealed record Pointer(Edit<PointerSample> Stroke, int Clicks) : InputEvent {
        internal Option<InputEvent> Streamed(bool pressed) => Stroke.Value.Map(InputEvent (sample) => pressed ? this : new Hover(Some(sample.At)) { Modifiers = Modifiers });
    }

    public sealed record Hover(Option<SKPoint> At) : InputEvent;

    public sealed record Scroll(SKPoint At, Edit<Vector2> Delta) : InputEvent;

    public sealed record Magnify(SKPoint At, Edit<float> Amount) : InputEvent;

    public sealed record Rotate(SKPoint At, Edit<float> Radians) : InputEvent;

    public sealed record Drop(SKPoint At, Edit<Transfer> Transfer) : InputEvent;

    public sealed record Perform(Act Act, Target Target) : InputEvent;

    public static Option<InputEvent> Pointed(Edit<PointerSample> stroke, bool primary, bool secondary, int clicks, KeyModifiers modifiers)
        => stroke.Phase.Switch(
            (Pointer: new Pointer(stroke, clicks) { Modifiers = modifiers }, Primary: primary, Secondary: secondary),
            begin: static held => held.Pointer.Stroke.Value.Map(InputEvent (sample) => held.Secondary ? new Perform(Act.ShowMenu, new Target.At(sample.At)) { Modifiers = held.Pointer.Modifiers } : held.Pointer),
            preview: static held => held.Pointer.Streamed(held.Primary),
            step: static held => held.Pointer.Streamed(held.Primary),
            commit: static held => held.Pointer.Stroke.Value.Filter(_ => held.Primary).Map(InputEvent (_) => held.Pointer),
            cancel: static held => Some<InputEvent>(held.Pointer));

    public static Option<InputEvent> Keyed(Option<Mount> mount, Shortcut stroke)
        => (mount.Bind(held => AutomationElement.Flattened(held.Tree).Find(element => element.Accessible.Shortcut == Some(stroke))).Map(static element => new Perform(Act.Press, new Target.Element(element.Id)))
            || (stroke switch {
                (ConsoleKey.Tab, { Shift: true }) => Act.Previous,
                (ConsoleKey.Tab, _) => Act.Next,
                (ConsoleKey.Home, { Primary: true }) => Act.Top,
                (ConsoleKey.End, { Primary: true }) => Act.Bottom,
                (ConsoleKey.A, { Primary: true }) => Act.SelectAll,
                (ConsoleKey.Enter, _) => Act.Confirm,
                (ConsoleKey.Spacebar, _) => Act.Press,
                (ConsoleKey.Escape, _) => Act.Cancel,
                (ConsoleKey.LeftArrow, _) => Act.Left,
                (ConsoleKey.RightArrow, _) => Act.Right,
                (ConsoleKey.UpArrow, _) => Act.Up,
                (ConsoleKey.DownArrow, _) => Act.Down,
                (ConsoleKey.PageUp, _) => Act.PageUp,
                (ConsoleKey.PageDown, _) => Act.PageDown,
                (ConsoleKey.Home, _) => Act.Home,
                (ConsoleKey.End, _) => Act.End,
                (ConsoleKey.Delete or ConsoleKey.Backspace, _) => Act.Delete,
                _ => Option<Act>.None,
            }).Map(static act => new Perform(act, new Target.Focused())))
        .Map(InputEvent (perform) => perform with { Modifiers = stroke.Modifiers });
}
