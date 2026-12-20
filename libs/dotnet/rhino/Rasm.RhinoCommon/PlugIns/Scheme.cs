using System.Reflection;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.Traversals;
using Rasm.Presentation.Editing;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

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
           select names.Exists(name => name == active) ? names : names.Add(active);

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

public sealed record SchemeDefinition {
    public Option<WindowLayout> Layout { get; init; }
    public Option<DisplayModeSpec> Modes { get; init; }
    public Seq<RhinoTheme> Themes { get; init; }
    public Seq<IO<Unit>> FirstStart { get; init; }
    public Seq<IO<Unit>> Load { get; init; }

    internal IO<Unit> Applied(Scheme scheme, Assembly assembly)
        => from record in IO.lift(() => SettingsNode.Current.Map(node => Preference.Stored<string>(node.Child(nameof(Scheme)), new Key.Named(scheme.FolderName))))
           from version in IO.lift(() => Conversions.Required(assembly.GetName().Version, subject: assembly))
           let edition = Some(version.ToString())
           from held in record.Read
           from first in when(held != edition,
               from modes in Modes.Traverse(DisplayModes.Declared).As()
               from themes in unless(Themes.IsEmpty, RhinoTheme.Following(Themes)).As()
               from started in FirstStart.IterM(identity).Scoped()
               let recorded = record.Write(edition)
               from applied in Layout.Match(
                   Some: layout => Restored(layout, recorded),
                   None: () => recorded)
               select unit).As()
           from loaded in Load.IterM(identity).Scoped()
           select unit;

    private static IO<Unit> Restored(WindowLayout layout, IO<Unit> recorded)
        => (from pending in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
            let restore = IO.lift(static () => Optional(RhinoDoc.ActiveDoc).Filter(static doc => !doc.IsHeadless && !doc.IsClosing))
                .Bind(active => active.Traverse(doc => layout.Restore(doc) >> recorded >> Scopes.Clear(pending)).As().Map(unit))
            from watched in Scopes.Replace(pending, (HostLifecycle.Initialized + DocumentEvents.Activated.Signal()).PerTurn()
                .Within(_ => restore))
            from applied in restore
            select unit).Scoped().OnMainThread;
}
