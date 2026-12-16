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
    private const string Stored = "settings-" + Prefix;

    private static readonly FileExtension s_settings = FileExtension.Create(".xml");

    public static Scheme Default { get; } = Create("Default");

    public static Scheme Current => TryCreate(RhinoApp.SchemeName, out Scheme? current) ? current : Default;

    public static IO<Seq<Scheme>> Installed
        => IO.lift(static () => FolderPath.From(Path.Join(RhinoApp.GetDataDirectory(localUser: true, forceDirectoryCreation: false), "settings")))
            .Bind(static folder => folder.Files([s_settings]))
            .Map(static files => files.Choose(static file => Path.GetFileNameWithoutExtension(file.To()) switch {
                var stem when stem.StartsWith(Stored, StringComparison.OrdinalIgnoreCase) && TryCreate(stem[Stored.Length..], out Scheme? named) => Some(named),
                _ => Option<Scheme>.None,
            }));

    public string FolderName => NamePart.Create(Prefix + _value).To();

    public FolderPath Folder(SettingsLocation location)
        => FolderPath.Create(Path.Join(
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
        => from record in IO.lift(() => SettingsNode.Current.Map(node => Preference.Of(node.Child(nameof(Scheme)), new Key.Named(scheme.FolderName), "")))
           let version = Conversions.Unset(Optional(assembly.GetName().Version).Map(static held => held.ToString()))
           from held in record.Read
           from first in when(!string.Equals(held, version, StringComparison.Ordinal), First(toolbars, record.Write(version))).As()
           from loaded in Load.MapM(identity).Scoped()
           select unit;

    private IO<Unit> First(Option<RuiFile> toolbars, IO<Unit> recorded)
        => from modes in Modes.Traverse(DisplayModes.Declared).As()
           from themes in when(!Themes.IsEmpty, RhinoTheme.Following(Themes)).As()
           from started in FirstStart.MapM(identity).Scoped()
           let placed = toolbars.Match(Some: file => file.Place(Containers, recorded), None: () => recorded)
           from laid in Layout.Match(Some: layout => Laid(layout, placed), None: () => placed)
           select unit;

    private static IO<Unit> Laid(WindowLayout layout, IO<Unit> placed)
        => IO.lift(static () => Atom(0))
            .Bind(arrivals => DocumentEvents.Each(doc => IO.lift(() => arrivals.Swap(static count => count + 1))
                .Bind(count => when(count is 1, MainLoop.Post(layout.Restore(doc).Bind(_ => placed))).As())))
            .Scoped();
}
