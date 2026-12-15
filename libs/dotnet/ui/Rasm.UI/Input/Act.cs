using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using SuperLinq;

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

    private Act(PhysicalAxis along, int sign, Granularity granularity, Shortcut chord) : this(Some(new Bearing(along, sign, granularity)), offered: false, activates: false, [chord]) { }

    internal Option<Bearing> Toward { get; }
    internal bool Offered { get; }
    internal bool Activates { get; }
    internal Seq<Shortcut> Keys { get; }

    public static Option<Act> Of(KeyName key, KeyModifiers modifiers)
        => toSeq(toSeq(Items)
                .Bind(act => act.Keys.Filter(chord => chord.Struck(key, modifiers & chord.Modifiers)).Map(chord => (Act: act, Held: int.PopCount((int)chord.Modifiers))))
                .MaxItemsBy(static struck => struck.Held))
            .Head.Map(static struck => struck.Act);

    private static Shortcut Chord(KeyName key, KeyModifiers held = KeyModifiers.None) => new Shortcut.Pressed(key) { Modifiers = held };
}
