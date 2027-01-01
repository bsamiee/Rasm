using System.Buffers;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Text;
using Rasm.Editing.Quantities;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Typography;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum KeyModifiers { None = 0, Primary = 1, Option = 1 << 1, Shift = 1 << 2, Control = 1 << 3, All = Primary | Option | Shift | Control }

public readonly union KeyEquivalent(char, ConsoleKey) : IEquatable<KeyEquivalent> {
    public static bool operator ==(KeyEquivalent left, KeyEquivalent right) => left.Equals(right);
    public static bool operator !=(KeyEquivalent left, KeyEquivalent right) => !left.Equals(right);

    public bool Equals(KeyEquivalent other) => Equals(Value, other.Value);
    public override bool Equals([NotNullWhen(true)] object? obj) => obj is KeyEquivalent other && Equals(other);

    public override int GetHashCode() => HashCode.Combine(Value);

    // --- [KEYS]

    public KeyEquivalent Canonical
        => this switch {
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
            ConsoleKey => this,
            null => this,
        };

    internal Option<string> NumericText(NumberFormatInfo format)
        => Canonical switch {
            char glyph when StartsNumber([glyph], format) => char.ToString(glyph),
            char => None,
            ConsoleKey digit and >= ConsoleKey.NumPad0 and <= ConsoleKey.NumPad9 => (digit - ConsoleKey.NumPad0).ToString(CultureInfo.InvariantCulture),
            ConsoleKey.Decimal => format.NumberDecimalSeparator,
            ConsoleKey.Subtract => format.NegativeSign,
            ConsoleKey.Add => format.PositiveSign,
            ConsoleKey or null => None,
        };

    public bool IsTextKey(KeyModifiers modifiers, ModifierConvention convention)
        => (!convention.IsCommand(modifiers) || convention.Normalize(modifiers).Matches(convention.Normalize(convention.Typing), KeyModifiers.Shift)) && (Canonical switch {
            char glyph => !char.IsControl(glyph) && !char.IsSurrogate(glyph),
            ConsoleKey.Decimal or ConsoleKey.Add or ConsoleKey.Subtract or ConsoleKey.Divide or ConsoleKey.Multiply => true,
            ConsoleKey and >= ConsoleKey.NumPad0 and <= ConsoleKey.NumPad9 => true,
            ConsoleKey or null => false,
        });

    // --- [NUMBERS]

    internal static bool StartsNumber(ReadOnlySpan<char> text, NumberFormatInfo format)
        => Rune.DecodeFromUtf16(text, out Rune first, out _) is OperationStatus.Done
            && (Rune.IsDigit(first) || StartsSign(text, format) || StartsSign(text, NumberFormatInfo.InvariantInfo));

    private static bool StartsSign(ReadOnlySpan<char> text, NumberFormatInfo format)
        => HasPrefix(text, format.NumberDecimalSeparator) || HasPrefix(text, format.PositiveSign) || HasPrefix(text, format.NegativeSign);

    private static bool HasPrefix(ReadOnlySpan<char> text, string prefix) => prefix.Length > 0 && text.StartsWith(prefix, StringComparison.Ordinal);
}

public sealed record ModifierConvention {
    public static ModifierConvention Apple { get; } = new() {
        Word = KeyModifiers.Option,
        Line = KeyModifiers.Primary,
        Signs = [(KeyModifiers.Control, "⌃"), (KeyModifiers.Option, "⌥"), (KeyModifiers.Shift, "⇧"), (KeyModifiers.Primary, "⌘")],
        KeySign = static key => key.Canonical switch {
            ConsoleKey.Escape => "⎋",
            ConsoleKey.Tab => "⇥",
            ConsoleKey.Enter => "↩",
            ConsoleKey.Backspace => "⌫",
            ConsoleKey.Delete => "⌦",
            ConsoleKey.Insert => "⎀",
            ConsoleKey.Home => "↖",
            ConsoleKey.End => "↘",
            ConsoleKey.PageUp => "⇞",
            ConsoleKey.PageDown => "⇟",
            ConsoleKey.LeftArrow => "←",
            ConsoleKey.RightArrow => "→",
            ConsoleKey.UpArrow => "↑",
            ConsoleKey.DownArrow => "↓",
            char glyph and not ' ' => char.ToString(char.ToUpperInvariant(glyph)),
            char or ConsoleKey or null => None,
        },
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
    public (float Alignment, float Horizontal, float Vertical) NavigationWeights { get; init; } = (5f, 30f, 2f);
    public Seq<(KeyModifiers Flag, string Sign)> Signs { get; init => field = value.Strict(); }
    public Func<KeyEquivalent, Option<string>> KeySign { get; init; } = static _ => None;
    public Func<KeyEquivalent, KeyModifiers, Option<InputAction>> Bindings { get; init; } = InputAction.Of;
    public Seq<((KeyEquivalent Key, KeyModifiers Modifiers) Stroke, InputEvent.TextInput Command)> Edits { get; init; } = [
        (('z', KeyModifiers.Primary), new InputEvent.TextInput.Undo()),
        (('z', KeyModifiers.Primary | KeyModifiers.Shift), new InputEvent.TextInput.Redo()),
        (('y', KeyModifiers.Primary), new InputEvent.TextInput.Redo()),
    ];
    public Func<InputAction, bool> Repeats { get; init; } = static act => act.Repeats;

    public static ModifierConvention Current => OperatingSystem.IsMacOS() ? Apple : Standard;

    public KeyModifiers Normalize(KeyModifiers modifiers)
        => ControlIsPrimary && modifiers.HasFlag(KeyModifiers.Control) ? (modifiers & ~KeyModifiers.Control) | KeyModifiers.Primary : modifiers;

    internal bool IsCommand(KeyModifiers modifiers) => Normalize(modifiers).Includes(KeyModifiers.Primary);
    internal bool Bypasses(KeyModifiers modifiers) => Normalize(modifiers).Includes(Normalize(Bypass));
    internal bool ExtendsSelection(KeyModifiers modifiers) => Normalize(modifiers).Includes(Normalize(Extend));

    public string Format(KeyModifiers modifiers) {
        KeyModifiers normalized = Normalize(modifiers);
        return string.Concat(Signs.Filter(sign => normalized.Includes(Normalize(sign.Flag))).Map(static sign => sign.Sign));
    }

    internal Option<InputEvent.TextInput.Move> TextMoveFor(InputAction act, KeyModifiers modifiers) {
        KeyModifiers normalized = Normalize(modifiers);
        return act.Toward.Map(toward => {
            bool horizontal = toward.Along == PhysicalAxis.Horizontal;
            CaretDirection arrow = toward.Sign > 0
                ? toward.Along.Map(horizontal: CaretDirection.Right, vertical: CaretDirection.Down)
                : toward.Along.Map(horizontal: CaretDirection.Left, vertical: CaretDirection.Up);
            (CaretDirection direction, TextGranularity by) = toward.Granularity.Map(
                step: (arrow, Step(normalized, horizontal)),
                page: (arrow, TextGranularity.Page),
                end: (toward.Sign > 0 ? CaretDirection.Forward : CaretDirection.Backward,
                    horizontal && !normalized.Includes(KeyModifiers.Primary) ? TextGranularity.Line : TextGranularity.Document));
            return new InputEvent.TextInput.Move(direction, by, ExtendsSelection(normalized));
        });
    }

    internal InputEvent.TextInput.Delete DeleteFor(KeyModifiers modifiers, bool forward)
        => new(forward ? CaretDirection.Forward : CaretDirection.Backward, Step(Normalize(modifiers), horizontal: true));

    private TextGranularity Step(KeyModifiers normalized, bool horizontal)
        => (normalized.Includes(Normalize(Line)), normalized.Includes(Normalize(Word))) switch {
            (true, _) => horizontal ? TextGranularity.Line : TextGranularity.Document,
            (false, true) => horizontal ? TextGranularity.Word : TextGranularity.Paragraph,
            (false, false) => TextGranularity.Character,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ModifierFlags {
    extension(KeyModifiers modifiers) {
        internal bool Matches(KeyModifiers required, KeyModifiers allowed = KeyModifiers.None)
            => modifiers.HasFlag(required) && (modifiers & ~(required | allowed)) is KeyModifiers.None;

        internal StepSize StepSize
            => modifiers.HasFlag(KeyModifiers.Option) ? StepSize.Fine
                : modifiers.HasFlag(KeyModifiers.Shift) ? StepSize.Coarse : StepSize.Normal;

        internal bool Includes(KeyModifiers flags) => flags is not KeyModifiers.None && modifiers.HasFlag(flags);
    }
}
