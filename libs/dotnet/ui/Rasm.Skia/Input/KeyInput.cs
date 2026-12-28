using System.Buffers;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Typography;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ModifierConvention {
    public static ModifierConvention Apple { get; } = new() {
        Word = KeyModifiers.Option,
        Line = KeyModifiers.Primary,
        Signs = [(KeyModifiers.Control, "⌃"), (KeyModifiers.Option, "⌥"), (KeyModifiers.Shift, "⇧"), (KeyModifiers.Primary, "⌘")],
        KeySign = static key => Named(key.Canonical, symbols: true),
    };

    public static ModifierConvention Standard { get; } = new() {
        ControlIsPrimary = true,
        Word = KeyModifiers.Primary,
        Line = KeyModifiers.None,
        Typing = KeyModifiers.Primary | KeyModifiers.Option,
        Signs = [(KeyModifiers.Primary, "Ctrl+"), (KeyModifiers.Option, "Alt+"), (KeyModifiers.Shift, "Shift+")],
    };

    public bool ControlIsPrimary { get; init; }
    public KeyModifiers Word { get; init; }
    public KeyModifiers Line { get; init; }
    public KeyModifiers Extend { get; init; } = KeyModifiers.Shift;
    public KeyModifiers Bypass { get; init; } = KeyModifiers.Option;
    public KeyModifiers Typing { get; init; }
    public Seq<(KeyModifiers Flag, string Sign)> Signs { get; init => field = value.Strict(); }
    public Func<KeyName, string> KeySign { get; init; } = static key => Named(key.Canonical, symbols: false);
    public Func<KeyName, KeyModifiers, Option<Act>> Bindings { get; init; } = Act.Of;
    public Func<Act, bool> Repeats { get; init; } = static act => act.Repeats;

    public static ModifierConvention Current => OperatingSystem.IsMacOS() ? Apple : Standard;

    public KeyModifiers Normalize(KeyModifiers modifiers) {
        KeyModifiers canonical = modifiers.Canonical;
        return ControlIsPrimary && canonical.HasFlag(KeyModifiers.Control)
            ? (canonical & ~KeyModifiers.Control) | KeyModifiers.Primary
            : canonical;
    }

    public bool IsCommand(KeyModifiers modifiers) => Normalize(modifiers).Includes(KeyModifiers.Primary);

    public bool Bypasses(KeyModifiers modifiers) => Normalize(modifiers).Includes(Bypass);

    public bool ExtendsSelection(KeyModifiers modifiers) => Normalize(modifiers).Includes(Extend);

    public string Format(KeyModifiers modifiers) {
        KeyModifiers canonical = Normalize(modifiers);
        return string.Concat(Signs.Filter(sign => canonical.Includes(sign.Flag)).Map(static sign => sign.Sign));
    }

    public Option<(TextMove Direction, bool Extend)> TextMoveFor(Act act, KeyModifiers modifiers) {
        KeyModifiers normalized = Normalize(modifiers);
        return act.Toward.Map(toward => {
            bool forward = toward.Sign > 0;
            bool horizontal = toward.Along == PhysicalAxis.Horizontal;
            TextMove document = forward ? TextMove.DocumentEnd : TextMove.DocumentStart;
            TextMove step = (horizontal, normalized.Includes(Line), normalized.Includes(Word)) switch {
                (true, true, _) => forward ? TextMove.LineRight : TextMove.LineLeft,
                (true, false, true) => forward ? TextMove.WordRight : TextMove.WordLeft,
                (true, false, false) => forward ? TextMove.Right : TextMove.Left,
                (false, true, _) => document,
                (false, false, _) => forward ? TextMove.Down : TextMove.Up,
            };
            return (toward.Granularity.Map(step: step, page: forward ? TextMove.PageDown : TextMove.PageUp,
                end: horizontal && !normalized.Includes(KeyModifiers.Primary) ? forward ? TextMove.LineEnd : TextMove.LineStart : document), normalized.Includes(Extend));
        });
    }

    internal TextEditCommand.Delete DeleteFor(KeyModifiers modifiers, bool forward) {
        KeyModifiers normalized = Normalize(modifiers);
        return new(forward, ByWord: normalized.Includes(Word), ToLineEnd: normalized.Includes(Line));
    }

    private static string Named(KeyName key, bool symbols) {
        string Sign(string symbol, string name) => symbols ? symbol : name;
        return key switch {
            ConsoleKey.Escape => Sign("⎋", "Esc"),
            ConsoleKey.Tab => Sign("⇥", "Tab"),
            ConsoleKey.Enter => Sign("↩", "Enter"),
            ConsoleKey.Backspace => Sign("⌫", "Backspace"),
            ConsoleKey.Delete => Sign("⌦", "Del"),
            ConsoleKey.Insert => Sign("⎀", "Insert"),
            ConsoleKey.Home => Sign("↖", "Home"),
            ConsoleKey.End => Sign("↘", "End"),
            ConsoleKey.PageUp => Sign("⇞", "Page up"),
            ConsoleKey.PageDown => Sign("⇟", "Page down"),
            ConsoleKey.LeftArrow => Sign("←", "Left arrow"),
            ConsoleKey.RightArrow => Sign("→", "Right arrow"),
            ConsoleKey.UpArrow => Sign("↑", "Up arrow"),
            ConsoleKey.DownArrow => Sign("↓", "Down arrow"),
            ' ' => Sign("Space", "Spacebar"),
            ',' => Sign(",", "Comma"),
            '.' => Sign(".", "Period"),
            '-' => Sign("-", "Minus sign"),
            char glyph => char.ToString(char.ToUpperInvariant(glyph)),
            ConsoleKey named => named.ToString(),
            null => "",
        };
    }
}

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
public sealed partial class Act {
    public static readonly Act Press = new([Chord(ConsoleKey.Spacebar)], activates: true);
    public static readonly Act Confirm = new([Chord(ConsoleKey.Enter, allowed: KeyModifiers.Shift)], activates: true);
    public static readonly Act Cancel = new([Chord(ConsoleKey.Escape)]);
    public static readonly Act ShowMenu = new([Chord(ConsoleKey.Applications, allowed: KeyModifiers.Shift), Chord(ConsoleKey.F10, KeyModifiers.Shift)]);
    public static readonly Act ScrollToVisible = new(offered: false);
    public static readonly Act Increment = new(repeats: true);
    public static readonly Act Decrement = new(repeats: true);
    public static readonly Act Reset = new();
    public static readonly Act Delete = new([Chord(ConsoleKey.Delete, allowed: KeyInput.AllModifiers), Chord(ConsoleKey.Backspace, allowed: KeyInput.AllModifiers)], repeats: true);
    public static readonly Act Copy = new([Chord('c', KeyModifiers.Primary), Chord(ConsoleKey.Insert, KeyModifiers.Primary)]);
    public static readonly Act Cut = new([Chord('x', KeyModifiers.Primary)]);
    public static readonly Act Paste = new([Chord('v', KeyModifiers.Primary), Chord(ConsoleKey.Insert, KeyModifiers.Shift)], repeats: true);
    public static readonly Act Next = new([Chord(ConsoleKey.Tab)], offered: false, repeats: true);
    public static readonly Act Previous = new([Chord(ConsoleKey.Tab, KeyModifiers.Shift)], offered: false, repeats: true);
    public static readonly Act SelectAll = new([Chord('a', KeyModifiers.Primary)], offered: false);
    public static readonly Act Left = new(PhysicalAxis.Horizontal, -1, Granularity.Step, Chord(ConsoleKey.LeftArrow, allowed: KeyInput.AllModifiers));
    public static readonly Act Right = new(PhysicalAxis.Horizontal, 1, Granularity.Step, Chord(ConsoleKey.RightArrow, allowed: KeyInput.AllModifiers));
    public static readonly Act Up = new(PhysicalAxis.Vertical, -1, Granularity.Step, Chord(ConsoleKey.UpArrow, allowed: KeyInput.AllModifiers));
    public static readonly Act Down = new(PhysicalAxis.Vertical, 1, Granularity.Step, Chord(ConsoleKey.DownArrow, allowed: KeyInput.AllModifiers));
    public static readonly Act PageUp = new(PhysicalAxis.Vertical, -1, Granularity.Page, Chord(ConsoleKey.PageUp, allowed: KeyModifiers.Shift | KeyModifiers.Option));
    public static readonly Act PageDown = new(PhysicalAxis.Vertical, 1, Granularity.Page, Chord(ConsoleKey.PageDown, allowed: KeyModifiers.Shift | KeyModifiers.Option));
    public static readonly Act Home = new(PhysicalAxis.Horizontal, -1, Granularity.End, Chord(ConsoleKey.Home, allowed: KeyModifiers.Shift));
    public static readonly Act End = new(PhysicalAxis.Horizontal, 1, Granularity.End, Chord(ConsoleKey.End, allowed: KeyModifiers.Shift));
    public static readonly Act Top = new(PhysicalAxis.Vertical, -1, Granularity.End, Chord(ConsoleKey.Home, KeyModifiers.Primary, KeyModifiers.Shift));
    public static readonly Act Bottom = new(PhysicalAxis.Vertical, 1, Granularity.End, Chord(ConsoleKey.End, KeyModifiers.Primary, KeyModifiers.Shift));

    internal Option<Bearing> Toward { get; }
    internal bool Offered { get; }
    internal bool Activates { get; }
    public bool Repeats { get; }
    public string Name { get; }
    private readonly Seq<(KeyName Key, KeyModifiers Required, KeyModifiers Allowed)> _keys;

    private static readonly Lazy<HashMap<KeyName, Seq<(KeyModifiers Required, KeyModifiers Allowed, Act Act)>>> s_bindings = new(static () =>
        toHashMap(toSeq(Items).Bind(static act => act._keys.Map(chord => (chord.Key, chord.Required, chord.Allowed, Act: act)))
            .GroupBy(static chord => chord.Key)
            .Select(static group => (group.Key, toSeq(group
                .OrderByDescending(static chord => int.PopCount((int)chord.Required))
                .ThenBy(static chord => int.PopCount((int)chord.Allowed))
                .Select(static chord => (chord.Required, chord.Allowed, chord.Act))).Strict()))));

    private Act(PhysicalAxis along, int sign, Granularity granularity, (KeyName Key, KeyModifiers Required, KeyModifiers Allowed) chord,
        [CallerMemberName] string name = "")
        : this(Some(new Bearing(along, sign, granularity)), offered: false, activates: false, repeats: true, name: name, keys: [chord]) { }

    private Act(Seq<(KeyName Key, KeyModifiers Required, KeyModifiers Allowed)> keys = default, bool offered = true, bool activates = false, bool repeats = false,
        [CallerMemberName] string name = "")
        : this(None, offered, activates, repeats, name: name, keys: keys) { }

    public static Option<Act> Of(KeyName key, KeyModifiers modifiers)
        => s_bindings.Value.Find(key.Canonical)
            .Bind(chords => chords.Find(chord => modifiers.Matches(chord.Required, chord.Allowed)))
            .Map(static chord => chord.Act);

    public static Option<Act> Of(KeyName key, KeyModifiers modifiers, ModifierConvention convention)
        => convention.Bindings(key.Canonical, convention.Normalize(modifiers));

    public static Option<Act> Of(InputEvent.Pressed pressed, Option<ModifierConvention> convention = default) {
        ModifierConvention policy = convention.IfNone(static () => ModifierConvention.Current);
        Option<Act> action = Of(pressed.Key, pressed.Modifiers, policy);
        return pressed.Repeated ? action.Filter(policy.Repeats) : action;
    }

    private static (KeyName Key, KeyModifiers Required, KeyModifiers Allowed) Chord(
        KeyName key, KeyModifiers required = KeyModifiers.None, KeyModifiers allowed = KeyModifiers.None)
        => (key.Canonical, required.Canonical, allowed.Canonical);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class KeyInput {
    public static readonly KeyModifiers AllModifiers = Enum.GetValues<KeyModifiers>().Aggregate(KeyModifiers.None, static (all, flag) => all | flag);

    public static bool StartsNumber(ReadOnlySpan<char> text, NumberFormatInfo format)
        => Rune.DecodeFromUtf16(text, out Rune first, out _) is OperationStatus.Done
            && (Rune.IsDigit(first) || StartsSign(text, format) || StartsSign(text, NumberFormatInfo.InvariantInfo));

    extension(KeyName key) {
        public KeyName Canonical
            => key switch {
                '\t' or '\u0019' => ConsoleKey.Tab,
                '\r' or '\n' or '\u0003' => ConsoleKey.Enter,
                '\u001b' => ConsoleKey.Escape,
                '\b' or '\u007f' => ConsoleKey.Backspace,
                char glyph => char.ToLowerInvariant(glyph),
                ConsoleKey named and ((>= ConsoleKey.D0 and <= ConsoleKey.D9) or (>= ConsoleKey.A and <= ConsoleKey.Z)) => char.ToLowerInvariant((char)named),
                ConsoleKey.Spacebar => ' ',
                ConsoleKey.OemComma => ',',
                ConsoleKey.OemPeriod => '.',
                ConsoleKey.OemMinus => '-',
                ConsoleKey.OemPlus => '=',
                ConsoleKey.Oem1 => ';',
                ConsoleKey.Oem2 => '/',
                ConsoleKey.Oem3 => '`',
                ConsoleKey.Oem4 => '[',
                ConsoleKey.Oem5 => '\\',
                ConsoleKey.Oem6 => ']',
                ConsoleKey.Oem7 => '\'',
                ConsoleKey => key,
                null => key,
            };

        public Option<string> NumericText(NumberFormatInfo format)
            => key.Canonical switch {
                char glyph when StartsNumber([glyph], format) => char.ToString(glyph),
                char => None,
                ConsoleKey digit and >= ConsoleKey.NumPad0 and <= ConsoleKey.NumPad9 => (digit - ConsoleKey.NumPad0).ToString(CultureInfo.InvariantCulture),
                ConsoleKey.Decimal => format.NumberDecimalSeparator,
                ConsoleKey.Subtract => format.NegativeSign,
                ConsoleKey.Add => format.PositiveSign,
                ConsoleKey or null => None,
            };

        public bool IsTextKey(KeyModifiers modifiers, ModifierConvention convention)
            => (!convention.IsCommand(modifiers) || convention.Normalize(modifiers).Matches(convention.Typing, KeyModifiers.Shift)) && (key.Canonical switch {
                char glyph => !char.IsControl(glyph) && !char.IsSurrogate(glyph),
                ConsoleKey.Decimal or ConsoleKey.Add or ConsoleKey.Subtract or ConsoleKey.Divide or ConsoleKey.Multiply => true,
                ConsoleKey and >= ConsoleKey.NumPad0 and <= ConsoleKey.NumPad9 => true,
                ConsoleKey or null => false,
            });
    }

    extension(KeyModifiers modifiers) {
        public KeyModifiers Canonical => modifiers & AllModifiers;

        public bool Matches(KeyModifiers required, KeyModifiers allowed = KeyModifiers.None) {
            KeyModifiers canonical = modifiers & AllModifiers;
            KeyModifiers expected = required & AllModifiers;
            return canonical.HasFlag(expected) && (canonical & ~(expected | (allowed & AllModifiers))) is KeyModifiers.None;
        }

        internal bool Includes(KeyModifiers flags) => flags is not KeyModifiers.None && modifiers.HasFlag(flags);
    }

    private static bool StartsSign(ReadOnlySpan<char> text, NumberFormatInfo format)
        => HasPrefix(text, format.NumberDecimalSeparator) || HasPrefix(text, format.PositiveSign) || HasPrefix(text, format.NegativeSign);

    private static bool HasPrefix(ReadOnlySpan<char> text, string prefix) => prefix.Length > 0 && text.StartsWith(prefix, StringComparison.Ordinal);
}
