using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Reflection;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LocalText {
    private const int Context = 0;

    public static CultureInfo Culture {
        get {
            try {
                return CultureInfo.GetCultureInfo(Localization.CurrentLanguageId);
            }
            catch (CultureNotFoundException) {
                return CultureInfo.CurrentUICulture;
            }
        }
    }

    public static string Varies => Of("Varies").Local;

    public static Comparison<string> Order { get; } = Localization.LogicalSort;

    public static LocalizeStringPair Of([StringSyntax(StringSyntaxAttribute.CompositeFormat)] string english, params ReadOnlySpan<object?> arguments) {
        string local = Session.Assembly.Map(assembly => Localization.LocalizeString(english, assembly, Context)).IfFail(english);
        return arguments.IsEmpty ? new LocalizeStringPair(english, local) : Formatted(english, local, arguments);
    }

    public static LocalizeStringPair Option(string english) => Localized(english, Localization.LocalizeCommandOptionName);

    public static LocalizeStringPair Value(string english) => Localized(english, Localization.LocalizeCommandOptionValue);

    private static LocalizeStringPair Localized(string english, Func<string, Assembly, int, LocalizeStringPair> localize)
        => Session.Assembly.Map(assembly => localize(english, assembly, Context)).IfFail(_ => new LocalizeStringPair(english, english));

    private static LocalizeStringPair Formatted(string english, string local, ReadOnlySpan<object?> arguments) {
        string invariant = string.Format(CultureInfo.InvariantCulture, english, arguments);
        CultureInfo culture = Culture;
        try {
            return new LocalizeStringPair(invariant, string.Format(culture, local, arguments));
        }
        catch (FormatException) when (!string.Equals(local, english, StringComparison.Ordinal)) {
            return new LocalizeStringPair(invariant, string.Format(culture, english, arguments));
        }
    }
}
