using System.ComponentModel;
using System.Globalization;

namespace Rasm.Editing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class NativeDigits {
    private static readonly string[] s_plain = NumberFormatInfo.InvariantInfo.NativeDigits;

    extension(CultureInfo culture) {
        [Description("Writes a number or a date in the digits of the culture, as ۳ for 3. The runtime takes its separators from a culture and never its digits")]
        public string Figure(IFormattable value, string? format = null) => culture.WithDigits(value.ToString(format, culture));

        [Description("Puts the digits of the culture in place of plain ones")]
        public string WithDigits(string text) {
            string[] digits = culture.NumberFormat.NativeDigits;
            return digits.AsSpan().SequenceEqual(s_plain) ? text
                : string.Concat(text.Select(character => char.IsAsciiDigit(character) ? digits[character - '0'] : char.ToString(character)));
        }
    }
}
