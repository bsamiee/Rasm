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

    public Fin<FolderPath> Folder(SettingsLocation location)
        => FolderPath.From(Path.Join(
            location switch {
                SettingsLocation.User { PlugIn: var plugIn } => plugIn.SettingsDirectory,
                SettingsLocation.AllUsers { PlugIn: var plugIn } => plugIn.SettingsDirectoryAllUsers,
                SettingsLocation.Skinned { Skin: var skin } => skin.SettingsDirectory,
            },
            FolderName));

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (value, validationError) = value.TrimOrNullify() switch {
            { } trimmed => (trimmed, default(Fault<RhinoReason>)),
            null => (value, Fault.Of(RhinoReason.Invalid, value)),
        };
}

public closed record SettingsLocation {
    public sealed record User(PlugIn PlugIn) : SettingsLocation;

    public sealed record AllUsers(PlugIn PlugIn) : SettingsLocation;

    public sealed record Skinned(Skin Skin) : SettingsLocation;
}
