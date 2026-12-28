using System.ComponentModel;
using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class Granularity {
    public static readonly Granularity Step = new(static (step, _) => Some(InputCoordinates.Finite(step)));
    public static readonly Granularity Page = new(static (_, page) => Some(InputCoordinates.Finite(page)));
    public static readonly Granularity End = new(static (_, _) => Option<float>.None);

    [UseDelegateFromConstructor]
    internal partial Option<float> Distance(float step, float page);
}

internal sealed record Bearing(PhysicalAxis Along, int Sign, Granularity Granularity);

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public sealed partial class InputAction {
    public static readonly InputAction Press = new([Chord(ConsoleKey.Spacebar)], activates: true);
    public static readonly InputAction Confirm = new([Chord(ConsoleKey.Enter, allowed: KeyModifiers.Shift)], activates: true);
    public static readonly InputAction Cancel = new([Chord(ConsoleKey.Escape)]);
    public static readonly InputAction ShowMenu = new([Chord(ConsoleKey.Applications, allowed: KeyModifiers.Shift), Chord(ConsoleKey.F10, KeyModifiers.Shift)]);
    public static readonly InputAction Focus = new(offered: false);
    public static readonly InputAction ScrollToVisible = new(offered: false);
    public static readonly InputAction Increment = new(repeats: true);
    public static readonly InputAction Decrement = new(repeats: true);
    public static readonly InputAction Reset = new();
    public static readonly InputAction Delete = new([Chord(ConsoleKey.Delete, allowed: KeyModifiers.All), Chord(ConsoleKey.Backspace, allowed: KeyModifiers.All)], repeats: true);
    public static readonly InputAction Copy = new([Chord('c', KeyModifiers.Primary), Chord(ConsoleKey.Insert, KeyModifiers.Primary)]);
    public static readonly InputAction Cut = new([Chord('x', KeyModifiers.Primary)]);
    public static readonly InputAction Paste = new([Chord('v', KeyModifiers.Primary), Chord(ConsoleKey.Insert, KeyModifiers.Shift)], repeats: true);
    public static readonly InputAction Next = new([Chord(ConsoleKey.Tab)], offered: false, repeats: true);
    public static readonly InputAction Previous = new([Chord(ConsoleKey.Tab, KeyModifiers.Shift)], offered: false, repeats: true);
    public static readonly InputAction SelectAll = new([Chord('a', KeyModifiers.Primary)], offered: false);
    public static readonly InputAction Left = new(PhysicalAxis.Horizontal, -1, Granularity.Step, Chord(ConsoleKey.LeftArrow, allowed: KeyModifiers.All));
    public static readonly InputAction Right = new(PhysicalAxis.Horizontal, 1, Granularity.Step, Chord(ConsoleKey.RightArrow, allowed: KeyModifiers.All));
    public static readonly InputAction Up = new(PhysicalAxis.Vertical, -1, Granularity.Step, Chord(ConsoleKey.UpArrow, allowed: KeyModifiers.All));
    public static readonly InputAction Down = new(PhysicalAxis.Vertical, 1, Granularity.Step, Chord(ConsoleKey.DownArrow, allowed: KeyModifiers.All));
    public static readonly InputAction PageUp = new(PhysicalAxis.Vertical, -1, Granularity.Page, Chord(ConsoleKey.PageUp, allowed: KeyModifiers.Shift | KeyModifiers.Option));
    public static readonly InputAction PageDown = new(PhysicalAxis.Vertical, 1, Granularity.Page, Chord(ConsoleKey.PageDown, allowed: KeyModifiers.Shift | KeyModifiers.Option));
    public static readonly InputAction Home = new(PhysicalAxis.Horizontal, -1, Granularity.End, Chord(ConsoleKey.Home, allowed: KeyModifiers.Shift));
    public static readonly InputAction End = new(PhysicalAxis.Horizontal, 1, Granularity.End, Chord(ConsoleKey.End, allowed: KeyModifiers.Shift));
    public static readonly InputAction Top = new(PhysicalAxis.Vertical, -1, Granularity.End, Chord(ConsoleKey.Home, KeyModifiers.Primary, KeyModifiers.Shift));
    public static readonly InputAction Bottom = new(PhysicalAxis.Vertical, 1, Granularity.End, Chord(ConsoleKey.End, KeyModifiers.Primary, KeyModifiers.Shift));

    internal Option<Bearing> Toward { get; }
    internal bool Offered { get; }
    internal bool Activates { get; }
    public bool Repeats { get; }
    public string Name { get; }
    private readonly Seq<(KeyEquivalent Key, KeyModifiers Required, KeyModifiers Allowed)> _keys;

    private static readonly Lazy<HashMap<KeyEquivalent, Seq<(KeyModifiers Required, KeyModifiers Allowed, InputAction InputAction)>>> s_bindings = new(static () =>
        toHashMap(toSeq(Items).Bind(static act => act._keys.Map(chord => (chord.Key, chord.Required, chord.Allowed, InputAction: act)))
            .GroupBy(static chord => chord.Key)
            .Select(static group => (group.Key, toSeq(group
                .OrderByDescending(static chord => int.PopCount((int)chord.Required))
                .ThenBy(static chord => int.PopCount((int)chord.Allowed))
                .Select(static chord => (chord.Required, chord.Allowed, chord.InputAction))).Strict()))));

    private InputAction(PhysicalAxis along, int sign, Granularity granularity, (KeyEquivalent Key, KeyModifiers Required, KeyModifiers Allowed) chord,
        [CallerMemberName] string name = "")
        : this(Some(new Bearing(along, sign, granularity)), offered: false, activates: false, repeats: true, name: name, keys: [chord]) { }

    private InputAction(Seq<(KeyEquivalent Key, KeyModifiers Required, KeyModifiers Allowed)> keys = default, bool offered = true, bool activates = false, bool repeats = false,
        [CallerMemberName] string name = "")
        : this(None, offered, activates, repeats, name: name, keys: keys) { }

    public string Label(CultureInfo culture) => Messages.Of(typeof(InputAction).Assembly).Localized(culture, $"{nameof(InputAction)}.{Name}", Name);

    [Description("The action a stroke stands for on every system. A ModifierConvention can answer before it")]
    public static Option<InputAction> Of(KeyEquivalent key, KeyModifiers modifiers)
        => s_bindings.Value.Find(key.Canonical)
            .Bind(chords => chords.Find(chord => modifiers.Matches(chord.Required, chord.Allowed)))
            .Map(static chord => chord.InputAction);

    private static (KeyEquivalent Key, KeyModifiers Required, KeyModifiers Allowed) Chord(
        KeyEquivalent key, KeyModifiers required = KeyModifiers.None, KeyModifiers allowed = KeyModifiers.None)
        => (key.Canonical, required, allowed);
}
