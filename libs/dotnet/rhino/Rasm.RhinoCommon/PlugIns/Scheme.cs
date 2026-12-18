using System.Reflection;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.Traversals;
using Rasm.UI.Editing;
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

    public static IO<Seq<Scheme>> Installed
        => from active in IO.lift(static () => Current)
           from folder in IO.lift(static () => FolderPath.From(Path.Join(FileSettings.GetDataFolder(currentUser: true), "settings"))
               .MapFail(static error => OperatingSystem.IsMacOS() ? Fault.Of(RhinoReason.Unavailable, typeof(Scheme)) : error))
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
    public Func<ToolbarContainer, bool> Containers { get; init; } = static container => container.Visible;
    public Option<DisplayModeSpec> Modes { get; init; }
    public Seq<RhinoTheme> Themes { get; init; }
    public Seq<IO<Unit>> FirstStart { get; init; }
    public Seq<IO<Unit>> Load { get; init; }

    internal IO<Unit> Applied(Scheme scheme, Option<RuiFile> toolbars, Assembly assembly)
        => from record in IO.lift(() => SettingsNode.Current.Map(node => Preference.Stored<string>(node.Child(nameof(Scheme)), new Key.Named(scheme.FolderName))))
           from version in IO.lift(() => Conversions.Required(assembly.GetName().Version, subject: assembly))
           let edition = Some(version.ToString())
           from held in record.Read
           from first in when(held != edition,
               from modes in Modes.Traverse(DisplayModes.Declared).As()
               from themes in unless(Themes.IsEmpty, RhinoTheme.Following(Themes)).As()
               from started in FirstStart.MapM(identity).Scoped()
               let recorded = record.Write(edition)
               let placed = toolbars.Match(Some: file => file.Place(Containers, recorded), None: () => recorded)
               from applied in Layout.Match(Some: layout => Restore(layout, placed), None: () => placed)
               select unit).As()
           from loaded in Load.MapM(identity).Scoped()
           select unit;

    private static IO<Unit> Restore(WindowLayout layout, IO<Unit> placed)
        => (from pending in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
            let restore = IO.lift(static () => Optional(RhinoDoc.ActiveDoc)).Bind(document =>
                document.Traverse(doc => layout.Restore(doc) >> placed >> Scopes.Clear(pending)).As().Map(unit))
            from watched in Scopes.Replace(pending,
                from post in MainLoop.Mailbox<Unit, Unit>(_ => restore)
                from attached in (DocumentEvents.Created.Signal() + DocumentEvents.Opened.Signal() + DocumentEvents.Activated.Signal())
                    .Within(_ => post(unit, unit))
                from queued in post(unit, unit)
                select unit)
            select unit).Scoped();
}
