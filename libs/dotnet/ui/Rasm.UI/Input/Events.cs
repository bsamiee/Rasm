using System.Numerics;
using Rasm.UI.Automation;
using SkiaSharp;

namespace Rasm.UI.Input;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Stylus(Fraction Pressure, Vector2 Tilt, bool Eraser);

public sealed record PointerSample(SKPoint At) {
    public Option<Stylus> Stylus { get; init; }
}

public sealed record KeyModifiers(bool Primary, bool Alternate, bool Shift) {
    public static KeyModifiers Empty { get; } = new(Primary: false, Alternate: false, Shift: false);
}

public sealed record Shortcut(ConsoleKey Key, KeyModifiers Modifiers) {
    private static readonly HashMap<ConsoleKey, (string Symbol, string Name)> s_named = HashMap(
        (ConsoleKey.Escape, ("⎋", "Esc")), (ConsoleKey.Tab, ("⇥", "Tab")), (ConsoleKey.Enter, ("↩", "Enter")), (ConsoleKey.Spacebar, ("Space", "Spacebar")),
        (ConsoleKey.Backspace, ("⌫", "Backspace")), (ConsoleKey.Delete, ("⌦", "Del")), (ConsoleKey.Insert, ("⎀", "Insert")), (ConsoleKey.Home, ("↖", "Home")), (ConsoleKey.End, ("↘", "End")),
        (ConsoleKey.PageUp, ("⇞", "Page up")), (ConsoleKey.PageDown, ("⇟", "Page down")), (ConsoleKey.LeftArrow, ("←", "Left arrow")), (ConsoleKey.RightArrow, ("→", "Right arrow")),
        (ConsoleKey.UpArrow, ("↑", "Up arrow")), (ConsoleKey.DownArrow, ("↓", "Down arrow")), (ConsoleKey.OemComma, (",", "Comma")), (ConsoleKey.OemPeriod, (".", "Period")),
        (ConsoleKey.OemMinus, ("-", "Minus sign")), (ConsoleKey.OemPlus, ("=", "=")), (ConsoleKey.Oem1, (";", ";")), (ConsoleKey.Oem2, ("/", "/")), (ConsoleKey.Oem3, ("`", "`")),
        (ConsoleKey.Oem4, ("[", "[")), (ConsoleKey.Oem5, ("\\", "\\")), (ConsoleKey.Oem6, ("]", "]")), (ConsoleKey.Oem7, ("'", "'")));

    internal string Spelled =>
        s_named.Find(Key).Map(static named => OperatingSystem.IsMacOS() ? named.Symbol : named.Name)
            .IfNone(() => Key is >= ConsoleKey.D0 and <= ConsoleKey.Z ? char.ToString((char)Key) : Key.ToString()) switch {
                var key when OperatingSystem.IsMacOS() => (Modifiers.Alternate ? "⌥" : "") + (Modifiers.Shift ? "⇧" : "") + (Modifiers.Primary ? "⌘" : "") + key,
                var key => string.Join('+', Seq((On: Modifiers.Primary, Name: "Ctrl"), (On: Modifiers.Alternate, Name: "Alt"), (On: Modifiers.Shift, Name: "Shift")).Filter(static held => held.On).Map(static held => held.Name).Add(key)),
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
    public static readonly Act Press = new(activates: true);
    public static readonly Act Confirm = new(activates: true);
    public static readonly Act Cancel = new(activates: false);
    public static readonly Act ShowMenu = new(activates: false);
    public static readonly Act ScrollToVisible = new(None);
    public static readonly Act Increment = new(activates: false);
    public static readonly Act Decrement = new(activates: false);
    public static readonly Act Reset = new(activates: false);
    public static readonly Act Delete = new(activates: false);
    public static readonly Act Next = new(None);
    public static readonly Act Previous = new(None);
    public static readonly Act SelectAll = new(None);
    public static readonly Act Left = new(Some(new Bearing(PhysicalAxis.Horizontal, -1, Granularity.Step)));
    public static readonly Act Right = new(Some(new Bearing(PhysicalAxis.Horizontal, 1, Granularity.Step)));
    public static readonly Act Up = new(Some(new Bearing(PhysicalAxis.Vertical, -1, Granularity.Step)));
    public static readonly Act Down = new(Some(new Bearing(PhysicalAxis.Vertical, 1, Granularity.Step)));
    public static readonly Act PageUp = new(Some(new Bearing(PhysicalAxis.Vertical, -1, Granularity.Page)));
    public static readonly Act PageDown = new(Some(new Bearing(PhysicalAxis.Vertical, 1, Granularity.Page)));
    public static readonly Act Home = new(Some(new Bearing(PhysicalAxis.Horizontal, -1, Granularity.End)));
    public static readonly Act End = new(Some(new Bearing(PhysicalAxis.Horizontal, 1, Granularity.End)));
    public static readonly Act Top = new(Some(new Bearing(PhysicalAxis.Vertical, -1, Granularity.End)));
    public static readonly Act Bottom = new(Some(new Bearing(PhysicalAxis.Vertical, 1, Granularity.End)));

    private Act(Option<Bearing> toward) : this(toward, offered: false, activates: false) { }

    private Act(bool activates) : this(None, offered: true, activates) { }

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
    public KeyModifiers Modifiers { get; init; } = KeyModifiers.Empty;

    public sealed record Pointer(Edit<PointerSample> Stroke, int Clicks) : InputEvent;

    public sealed record Hover(Option<SKPoint> At) : InputEvent;

    public sealed record Scroll(SKPoint At, Edit<Vector2> Delta) : InputEvent;

    public sealed record Magnify(SKPoint At, Edit<float> Amount) : InputEvent;

    public sealed record Rotate(SKPoint At, Edit<float> Radians) : InputEvent;

    public sealed record Drop(SKPoint At, Edit<Transfer> Transfer) : InputEvent;

    public sealed record Perform(Act Act, Target Target) : InputEvent;

    public static Option<InputEvent> Pointed(Edit<PointerSample> stroke, bool primary, bool secondary, int clicks, KeyModifiers modifiers) =>
        (stroke.Phase == EditPhase.Cancel
            ? Some<InputEvent>(new Pointer(stroke, clicks))
            : stroke.Value.Bind(sample =>
                stroke.Phase == EditPhase.Begin && secondary ? Some<InputEvent>(new Perform(Act.ShowMenu, new Target.At(sample.At)))
                : stroke.Phase == EditPhase.Begin || primary ? Some<InputEvent>(new Pointer(stroke, clicks))
                : stroke.Phase == EditPhase.Commit ? None
                : Some<InputEvent>(new Hover(Some(sample.At)))))
        .Map(input => input with { Modifiers = modifiers });

    public static Option<InputEvent> Keyed(Option<Mount> mount, Shortcut stroke) =>
        (mount.Bind(held => AutomationElement.Flattened(held.Tree).Find(element => element.Accessible.Shortcut == Some(stroke))).Map(static element => (InputEvent)new Perform(Act.Press, new Target.Element(element.Id)))
            | ((stroke.Key, stroke.Modifiers) switch {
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
            }).Map(static act => (InputEvent)new Perform(act, new Target.Focused())))
        .Map(input => input with { Modifiers = stroke.Modifiers });
}
