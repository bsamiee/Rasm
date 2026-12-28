using System.Reflection;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class Scheme {
    private const string Prefix = "Scheme__";
    public static Scheme Default { get; } = Create("Default");

    public static Scheme Current => TryCreate(RhinoApp.SchemeName, out Scheme? current) ? current : Default;

    public static IO<Scheme> Active => IO.lift(static () => Current).OnMainThread;

    public static IO<Seq<Scheme>> Installed
        => from active in Active
           from folder in IO.lift(static () => FolderPath.From(Path.Join(FileSettings.GetDataFolder(currentUser: true), "settings"))
               .MapFail(static error => OperatingSystem.IsMacOS() ? Fault.Of(RhinoReason.Unavailable, typeof(Scheme)) : error)).OnMainThread
           from files in folder.Files([FileExtension.Create(".xml")])
           let names = files.Choose(static file => {
               const string Stored = "settings-" + Prefix;
               string stem = Path.GetFileNameWithoutExtension(file.To());
               return stem.StartsWith(Stored, StringComparison.OrdinalIgnoreCase) && TryCreate(stem[Stored.Length..], out Scheme? named)
                   ? Some(named)
                   : Option<Scheme>.None;
           }).Strict()
           from available in IO.lift(Fault.Unless(!OperatingSystem.IsMacOS() || !names.IsEmpty, RhinoReason.Unavailable, (active, folder)))
           select toSeq(names.Add(active).Distinct()).Strict();

    public string FolderName => NamePart.Create(Prefix + _value).To();

    public Fin<FolderPath> Folder(PlugIn plugIn, bool allUsers = false) => Under(allUsers ? plugIn.SettingsDirectoryAllUsers : plugIn.SettingsDirectory);

    public Fin<FolderPath> Folder(Skin skin) => Under(skin.SettingsDirectory);

    private Fin<FolderPath> Under(string settings) => FolderPath.From(Path.Join(settings, FolderName));

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (value, validationError) = value.TrimOrNullify() switch {
            { } trimmed => (trimmed, default(Fault<RhinoReason>)),
            null => (value, Fault.Of(RhinoReason.Invalid, value)),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SessionFolders {
    extension(Session) {
        public static Fin<FolderPath> PackageFolder
            => (Session.PlugIn.Bind(static plugIn => FolderOf(plugIn.Assembly)) | Session.Assembly.Bind(FolderOf))
                .Bind(static folder => string.Equals(Path.GetFileName(folder.To()), "lib", StringComparison.OrdinalIgnoreCase)
                    ? Conversions.Required(Path.GetDirectoryName(folder.To()), subject: folder).Bind(FolderPath.From)
                    : folder);

        public static Fin<FolderPath> SettingsFolder
            => Session.PlugIn.Bind(static plugIn => Conversions.Present(plugIn.SettingsDirectory).ToFin(Fault.Of(RhinoReason.Missing, plugIn)).Bind(FolderPath.From));
    }

    private static Fin<FolderPath> FolderOf(Assembly assembly) => FilePath.From(assembly.Location).Map(static file => file.Folder);
}
