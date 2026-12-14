using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using Rhino.UI;

namespace Rasm.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LocalText {
    public static CultureInfo Culture => CultureInfo.GetCultureInfo(Localization.CurrentLanguageId);

    public static string Varies => Of("Varies").Local;

    public static LocalizeStringPair Of([StringSyntax(StringSyntaxAttribute.CompositeFormat)] string english, params ReadOnlySpan<object?> arguments) {
        LocalizeStringPair pair = Localization.LocalizeCommandOptionName(english, Session.Assembly, 0);
        return arguments.IsEmpty ? pair : new(string.Format(CultureInfo.InvariantCulture, pair.English, arguments), string.Format(Culture, pair.Local, arguments));
    }
}
