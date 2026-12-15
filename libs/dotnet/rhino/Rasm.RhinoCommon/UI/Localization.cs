using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Reflection;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LocalText {
    private const int Context = 0;

    public static CultureInfo Culture => CultureInfo.GetCultureInfo(Localization.CurrentLanguageId);

    public static string Varies => Of("Varies").Local;

    public static Comparison<string> Order { get; } = Localization.LogicalSort;

    public static LocalizeStringPair Of([StringSyntax(StringSyntaxAttribute.CompositeFormat)] string english, params ReadOnlySpan<object?> arguments) {
        string local = Session.Assembly.Map(assembly => Localization.LocalizeString(english, assembly, Context)).IfFail(english);
        return arguments.Length switch {
            0 => new LocalizeStringPair(english, local),
            _ => new LocalizeStringPair(string.Format(CultureInfo.InvariantCulture, english, arguments), string.Format(Culture, local, arguments)),
        };
    }

    public static LocalizeStringPair Option(string english) => Localized(english, Localization.LocalizeCommandOptionName);

    public static LocalizeStringPair Value(string english) => Localized(english, Localization.LocalizeCommandOptionValue);

    private static LocalizeStringPair Localized(string english, Func<string, Assembly, int, LocalizeStringPair> localize)
        => Session.Assembly.Map(assembly => localize(english, assembly, Context)).IfFail(() => new LocalizeStringPair(english, english));
}
