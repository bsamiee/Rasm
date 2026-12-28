using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Reflection;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LocalText {
    private const int Context = 0;

    public static CultureInfo Culture => Try.lift(static () => CultureInfo.GetCultureInfo(Localization.CurrentLanguageId)).Run().IfFail(static _ => CultureInfo.CurrentUICulture);

    public static Comparison<string> Order { get; } = Localization.LogicalSort;

    [Description("A name inside a sentence of another language, which keeps its own direction and leaves that of the sentence alone")]
    public static string Isolated(string name) => $"\u2068{name}\u2069";

    public static LocalizeStringPair Of([StringSyntax(StringSyntaxAttribute.CompositeFormat)] string english, params ReadOnlySpan<object?> arguments) {
        string local = Session.Assembly.Map(assembly => Localization.LocalizeString(english, assembly, Context)).IfFail(english);
        string invariant = arguments.IsEmpty ? english : string.Format(CultureInfo.InvariantCulture, english, arguments);
        return new LocalizeStringPair(invariant, arguments.IsEmpty ? local : Formatted(english, local, arguments));
    }

    public static LocalizeStringPair Option(string english) => Localized(english, Localization.LocalizeCommandOptionName);

    public static LocalizeStringPair Value(string english) => Localized(english, Localization.LocalizeCommandOptionValue);

    private static LocalizeStringPair Localized(string english, Func<string, Assembly, int, LocalizeStringPair> localize)
        => Session.Assembly.Map(assembly => localize(english, assembly, Context)).IfFail(_ => new LocalizeStringPair(english, english));

    private static string Formatted(string english, string local, ReadOnlySpan<object?> arguments) {
        CultureInfo culture = Culture;
        try {
            return string.Format(culture, local, arguments);
        } catch (FormatException) when (!string.Equals(local, english, StringComparison.Ordinal)) {
            return string.Format(culture, english, arguments);
        }
    }
}
