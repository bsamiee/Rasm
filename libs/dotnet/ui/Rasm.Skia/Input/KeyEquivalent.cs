using System.Buffers;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Text;
using Rasm.Editing.Quantities;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum KeyModifiers { None = 0, Primary = 1, Option = 1 << 1, Shift = 1 << 2, Control = 1 << 3 }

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

    public Option<string> NumericText(NumberFormatInfo format)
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
        => (!convention.IsCommand(modifiers) || convention.Normalize(modifiers).Matches(convention.Typing, KeyModifiers.Shift)) && (Canonical switch {
            char glyph => !char.IsControl(glyph) && !char.IsSurrogate(glyph),
            ConsoleKey.Decimal or ConsoleKey.Add or ConsoleKey.Subtract or ConsoleKey.Divide or ConsoleKey.Multiply => true,
            ConsoleKey and >= ConsoleKey.NumPad0 and <= ConsoleKey.NumPad9 => true,
            ConsoleKey or null => false,
        });

    // --- [NUMBERS]

    public static bool StartsNumber(ReadOnlySpan<char> text, NumberFormatInfo format)
        => Rune.DecodeFromUtf16(text, out Rune first, out _) is OperationStatus.Done
            && (Rune.IsDigit(first) || StartsSign(text, format) || StartsSign(text, NumberFormatInfo.InvariantInfo));

    private static bool StartsSign(ReadOnlySpan<char> text, NumberFormatInfo format)
        => HasPrefix(text, format.NumberDecimalSeparator) || HasPrefix(text, format.PositiveSign) || HasPrefix(text, format.NegativeSign);

    private static bool HasPrefix(ReadOnlySpan<char> text, string prefix) => prefix.Length > 0 && text.StartsWith(prefix, StringComparison.Ordinal);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ModifierFlags {
    public static readonly KeyModifiers All = Enum.GetValues<KeyModifiers>().Aggregate(KeyModifiers.None, static (all, flag) => all | flag);

    extension(KeyModifiers modifiers) {
        public KeyModifiers Canonical => modifiers & All;

        public bool Matches(KeyModifiers required, KeyModifiers allowed = KeyModifiers.None) {
            KeyModifiers canonical = modifiers & All;
            KeyModifiers expected = required & All;
            return canonical.HasFlag(expected) && (canonical & ~(expected | (allowed & All))) is KeyModifiers.None;
        }

        internal StepSize StepSize
            => modifiers.HasFlag(KeyModifiers.Option) ? StepSize.Fine
                : modifiers.HasFlag(KeyModifiers.Shift) ? StepSize.Coarse : StepSize.Normal;

        internal bool Includes(KeyModifiers flags) => flags is not KeyModifiers.None && modifiers.HasFlag(flags);
    }
}
