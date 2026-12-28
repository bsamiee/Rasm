using System.ComponentModel;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Foundation;
using Rasm.Editing;
using Rasm.Storage.Files;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;
using Rhino.UI;

namespace Rasm.RhinoCommon.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SessionSettings {
    private static readonly ConditionalWeakTable<Assembly, CultureInfo> s_spoken = [];

    extension(Session) {
        [Description("The language a plug-in speaks with a person. It is Rhino's, or the one their machine is set to where Rhino lacks that language and the plug-in brings it")]
        public static CultureInfo Language => Session.Assembly.Map(LanguageOf).IfFail(static _ => OfRhino);

        public static Fin<FolderPath> PackageFolder
            => (Session.PlugIn.Bind(static plugIn => FolderOf(plugIn.Assembly)) | Session.Assembly.Bind(FolderOf))
                .Bind(static folder => string.Equals(Path.GetFileName(folder.To()), "lib", StringComparison.OrdinalIgnoreCase)
                    ? Conversions.Required(Path.GetDirectoryName(folder.To()), subject: folder).Bind(FolderPath.From)
                    : folder);

        public static Fin<FolderPath> SettingsFolder
            => Session.PlugIn.Bind(static plugIn => Conversions.Present(plugIn.SettingsDirectory).ToFin(Fault.Of(RhinoReason.Missing, plugIn)).Bind(FolderPath.From));
    }

    private static Fin<FolderPath> FolderOf(Assembly assembly) => FilePath.From(assembly.Location).Map(static file => file.Folder);

    internal static CultureInfo LanguageOf(Assembly plugIn) => s_spoken.GetValue(plugIn, Spoken);

    private static CultureInfo OfRhino => Try.lift(static () => CultureInfo.GetCultureInfo(Localization.CurrentLanguageId)).Run().IfFail(static _ => CultureInfo.CurrentUICulture);

    private static CultureInfo Spoken(Assembly plugIn)
        => Try.lift(static () => OperatingSystem.IsMacOS() ? OfMac() : CultureInfo.CurrentUICulture).Run().ToOption()
            .Filter(machine => Messages.Languages(plugIn).Exists(held => SharesLanguage(held, machine)) && HostUtils.RunningInRhino && Lacks(machine))
            .IfNone(static () => OfRhino);

    [SupportedOSPlatform("macos")]
    private static CultureInfo OfMac() => CultureInfo.GetCultureInfo(NSLocale.PreferredLanguages[0]);

    private static bool Lacks(CultureInfo machine) {
        bool listed = Localization.GetLanguages(out SimpleArrayInt ids, out ClassArrayString names);
        using (ids)
        using (names)
            return listed && !toSeq(ids.ToArray()).Exists(id => SharesLanguage(CultureInfo.GetCultureInfo(id), machine));
    }

    private static bool SharesLanguage(CultureInfo first, CultureInfo second) => string.Equals(first.TwoLetterISOLanguageName, second.TwoLetterISOLanguageName, StringComparison.Ordinal);
}
