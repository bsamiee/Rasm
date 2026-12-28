using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rhino.UI;

namespace Rasm.RhinoCommon.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LocalText {
    private const int Context = 0;

    internal sealed record Speech(Assembly PlugIn, CultureInfo Culture) {
        private Messages Words { get; } = Messages.Of(PlugIn) | Messages.Of(typeof(LocalText).Assembly);

        internal string Pattern(string english) => Words.Resolve(Culture, english).IfNone(() => Tabled(english));

        internal string Said(string english) => Words.Localized(Culture, english, Tabled(english));

        internal string Written(string english, params Seq<(string Name, MessageValue Value)> arguments) => Words.Write(Culture, english, arguments);

        private string Tabled(string english) => Localization.LocalizeString(english, PlugIn, Context);
    }

    private static readonly ConditionalWeakTable<Assembly, Speech> s_speech = [];

    private static Option<Speech> Spoken => Session.Assembly.ToOption().Map(For);

    internal static Speech For(Assembly plugIn) => s_speech.GetValue(plugIn, static held => new Speech(held, SessionSettings.LanguageOf(held)));

    public static CultureInfo Culture => Session.Language;

    public static Comparison<string> Order { get; } = Localization.LogicalSort;

    public static string Isolated(string name) => $"\u2068{name}\u2069";

    public static LocalizeStringPair Of([StringSyntax(StringSyntaxAttribute.CompositeFormat)] string english, params ReadOnlySpan<object?> arguments)
        => arguments.IsEmpty
            ? new LocalizeStringPair(english, Spoken.Map(speech => speech.Said(english)).IfNone(english))
            : new LocalizeStringPair(string.Format(CultureInfo.InvariantCulture, english, arguments), Formatted(english, Spoken.Map(speech => speech.Pattern(english)).IfNone(english), arguments));

    public static string Write(string english, params Seq<(string Name, MessageValue Value)> arguments)
        => Spoken.Map(speech => speech.Written(english, arguments)).IfNone(() => Messages.Of(typeof(LocalText).Assembly).Write(Culture, english, arguments));

    public static Option<string> Translated(string english)
        => Conversions.Present(Of(english).Local).Filter(local => Culture.TwoLetterISOLanguageName is not "en" && !string.Equals(local, english, StringComparison.Ordinal));

    private static string Formatted(string english, string local, ReadOnlySpan<object?> arguments) {
        CultureInfo culture = Culture;
        try {
            return string.Format(culture, local, arguments);
        } catch (FormatException) when (!string.Equals(local, english, StringComparison.Ordinal)) {
            return string.Format(culture, english, arguments);
        }
    }
}
