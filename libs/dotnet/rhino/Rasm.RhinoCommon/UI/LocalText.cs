using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LocalText {
    private const int Context = 0;

    private sealed record Speech(Assembly PlugIn, CultureInfo Culture) {
        private Messages Words { get; } = Messages.Of(PlugIn) | Messages.Of(typeof(LocalText).Assembly);

        internal string Pattern(string english) => Words.Resolve(Culture, english).IfNone(() => Tabled(english));

        internal string Said(string english) => Words.Localized(Culture, english, Tabled(english));

        internal string Written(string english, Seq<(string Name, MessageValue Value)> arguments) => Words.Write(Culture, english, arguments);

        private string Tabled(string english) => Localization.LocalizeString(english, PlugIn, Context);
    }

    private static readonly ConditionalWeakTable<Assembly, Speech> s_speech = [];

    private static Option<Speech> Spoken => Session.Assembly.ToOption().Map(static plugIn => s_speech.GetValue(plugIn, static held => new Speech(held, Session.Language)));

    public static CultureInfo Culture => Session.Language;

    public static Comparison<string> Order { get; } = Localization.LogicalSort;

    [Description("A name inside a sentence of another language, which keeps its own direction and leaves that of the sentence alone")]
    public static string Isolated(string name) => $"\u2068{name}\u2069";

    [Description("A sentence with its translation, from the messages the plug-in has for its panels, or else from its table for Rhino")]
    public static LocalizeStringPair Of([StringSyntax(StringSyntaxAttribute.CompositeFormat)] string english, params ReadOnlySpan<object?> arguments)
        => arguments.IsEmpty
            ? new LocalizeStringPair(english, Spoken.Map(speech => speech.Said(english)).IfNone(english))
            : new LocalizeStringPair(string.Format(CultureInfo.InvariantCulture, english, arguments), Formatted(english, Spoken.Map(speech => speech.Pattern(english)).IfNone(english), arguments));

    [Description("A sentence as the messages of the plug-in translate it, with what it holds by name. A number as {count, number} takes the digits and the marks of the language")]
    public static string Write(string english, params Seq<(string Name, MessageValue Value)> arguments)
        => Spoken.Map(speech => speech.Written(english, arguments)).IfNone(() => Messages.Of(typeof(LocalText).Assembly).Write(Culture, english, arguments));

    [Description("The translation of a word a person types. A reader of English types the word a macro writes")]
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
