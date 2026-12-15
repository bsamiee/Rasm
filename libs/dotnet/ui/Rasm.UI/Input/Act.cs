using Rasm.UI.Interfaces;
using Rasm.UI.Layout;

namespace Rasm.UI.Input;

// --- [MODELS] --------------------------------------------------------------------------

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
    public static readonly Act Press = new(None, offered: true, activates: true);
    public static readonly Act Confirm = new(None, offered: true, activates: true);
    public static readonly Act Cancel = new(None, offered: true, activates: false);
    public static readonly Act ShowMenu = new(None, offered: true, activates: false);
    public static readonly Act ScrollToVisible = new(None, offered: false, activates: false);
    public static readonly Act Increment = new(None, offered: true, activates: false);
    public static readonly Act Decrement = new(None, offered: true, activates: false);
    public static readonly Act Reset = new(None, offered: true, activates: false);
    public static readonly Act Delete = new(None, offered: true, activates: false);
    public static readonly Act Copy = new(None, offered: true, activates: false);
    public static readonly Act Cut = new(None, offered: true, activates: false);
    public static readonly Act Paste = new(None, offered: true, activates: false);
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

    public static Option<Act> Of(KeyName key, KeyModifiers modifiers)
        => (Key: key, Primary: modifiers.HasFlag(KeyModifiers.Primary), Shift: modifiers.HasFlag(KeyModifiers.Shift)) switch {
            (ConsoleKey.Tab, _, true) => Previous,
            (ConsoleKey.Tab, _, false) => Next,
            (ConsoleKey.Home, true, _) => Top,
            (ConsoleKey.End, true, _) => Bottom,
            ('a' or 'A', true, _) => SelectAll,
            ('c' or 'C', true, _) => Copy,
            ('x' or 'X', true, _) => Cut,
            ('v' or 'V', true, _) => Paste,
            (ConsoleKey.Enter, _, _) => Confirm,
            (ConsoleKey.Spacebar or ' ', _, _) => Press,
            (ConsoleKey.Escape, _, _) => Cancel,
            (ConsoleKey.LeftArrow, _, _) => Left,
            (ConsoleKey.RightArrow, _, _) => Right,
            (ConsoleKey.UpArrow, _, _) => Up,
            (ConsoleKey.DownArrow, _, _) => Down,
            (ConsoleKey.PageUp, _, _) => PageUp,
            (ConsoleKey.PageDown, _, _) => PageDown,
            (ConsoleKey.Home, false, _) => Home,
            (ConsoleKey.End, false, _) => End,
            (ConsoleKey.Delete or ConsoleKey.Backspace, _, _) => Delete,
            (KeyName, bool, bool) => None,
        };
}
