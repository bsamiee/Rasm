using System.Runtime.CompilerServices;
using System.Text.Json.Nodes;
using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Persistence;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CanvasAppearanceMode {
    FollowRhino = 0,
    Light = 1,
    Dark = 2,
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class SettingsStore : IDisposable {
    private static readonly Lock s_registry = new();
    private static readonly ConditionalWeakTable<SettingsStore, SharedFile> s_open = [];
    private readonly SharedFile _shared;

    private SettingsStore(string location, Func<SettingsFile> open) {
        string path = Path.GetFullPath(location);
        lock (s_registry) {
            _shared = s_open.Select(static pair => pair.Value).FirstOrDefault(held => StringComparer.OrdinalIgnoreCase.Equals(held.Path, path))
                ?? new SharedFile(path, open());
            s_open.Add(this, _shared);
        }
    }

    public SettingsFile File => _shared.File;

    public string Location => File.File;

    public static SettingsStore InDefaultFolder(string name)
        => new(Path.Join(Folders.SettingsFolder, name + SettingsFile.Extension), () => SettingsFile.InDefaultFolder(name));

    public static SettingsStore At(FilePath path) => new(path.To(), () => new SettingsFile(path.To()));

    public static SettingsStore FromFolder(SettingsFolder folder, string name)
        => new(Path.Join(folder.Folder, name + SettingsFile.Extension), () => folder.GetSettings(name));

    // --- [TYPED]

    public IO<Option<T>> Read<T>(string key, int version = 0, int minimumVersion = 0, Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull
        => ReadEnvelope<T>(key, version, minimumVersion, migrations).Map(static envelope => envelope.Present);

    public IO<Envelope<T, JsonNode>> ReadEnvelope<T>(string key, int version = 0, int minimumVersion = 0, Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull
        => Serialized(file => Format(key, version, minimumVersion).Bind(format => format.Read<T>(file.Get(key, ""), migrations)));

    public IO<Unit> Write<T>(string key, T value, int version = 0) where T : notnull
        => Change(key, version, (file, format) => format.Encode(value).Map(encoded => fun(() => file.Set(key, encoded))()));

    public IO<Unit> Remove(string key, int version = 0)
        => Change(key, version, (file, _) => fun(() => { file.Node.RemoveItem(key); })());

    private static Fin<StoredJson> Format(string key, int version, int minimum)
        => !string.IsNullOrWhiteSpace(key) && minimum >= 0 && version >= minimum
            ? new StoredJson(key, version, minimum) : Fault.Of(RhinoReason.Invalid, (key, version, minimum));

    private IO<Unit> Change(string key, int version, Func<SettingsFile, StoredJson, Fin<Unit>> edit)
        => Serialized(file =>
            from format in Format(key, version, 0)
            from allowed in format.Writable(file.Get(key, ""))
            from edited in edit(file, format)
            from saved in Fault.Unless(Settings.SandBox || file.TrySaveSettingsToFile(), RhinoReason.Unwritable, (Location, key))
            select unit);

    // --- [LIFECYCLE]

    public IO<bool> Save() => Serialized(static file => Fin.Succ(file.TrySaveSettingsToFile()));

    public IO<bool> Reload() => Serialized(static file => Fin.Succ(file.TryLoadSettingsFromFile()));

    public IO<Unit> Clear() => Serialized(static file => Fin.Succ(fun(file.Clear)()));

    public IO<bool> Rename(string oldName, string newName) => Serialized(file => Fin.Succ(file.Rename(oldName, newName)));

    public SoftReloadStep ReloadStep(string? name = null) => new(name ?? $"gh2.settings:{Path.GetFileNameWithoutExtension(Location)}", Reload().Map(unit));

    public IO<Unit> RegisterSoftReload(string? name = null) => PlugInReload.RegisterSoft(ReloadStep(name));

    public static IO<Unit> SaveAllPending() => All(static file => file.TrySaveSettingsToFile());

    public static IO<Unit> ReloadAll() => All(static file => file.TryLoadSettingsFromFile());

    public static IO<Unit> RegisterSoftReloadAll(string name = "gh2.settings") => PlugInReload.RegisterSoft(new SoftReloadStep(name, ReloadAll()));

    public void Dispose() => ignore(_shared.Use(_ => s_open.Remove(this)));

    private IO<T> Serialized<T>(Func<SettingsFile, Fin<T>> action)
        => IO.lift(() => _shared.Use<Fin<T>>(file => s_open.TryGetValue(this, out _) ? action(file) : Fault.Of(RhinoReason.Unavailable, Location)));

    private static IO<Unit> All(Func<SettingsFile, bool> action)
        => IO.lift(static () => toSeq(s_open.GroupBy(static pair => pair.Value, static pair => pair.Key)).Strict())
            .Bind(groups => groups.IterM(handles => IO.lift(() => ignore(handles.Key.Use(file =>
                handles.Any(static handle => s_open.TryGetValue(handle, out _)) && action(file))))));

    private sealed class SharedFile(string path, SettingsFile file) {
        private readonly Lock _gate = new();
        internal string Path { get; } = path;
        internal SettingsFile File { get; } = file;

        internal T Use<T>(Func<SettingsFile, T> action) {
            lock (_gate) return action(File);
        }
    }

    // --- [FOLDERS]

    public static SettingsFolder OpenFolder(string relative) => new(relative);

    public static IO<Seq<string>> FileNames(SettingsFolder folder, string pattern = "*")
        => IO.lift(() => toSeq(folder.FileNames(pattern)).Strict());

    public static IO<Option<string>> ReadText(SettingsFolder folder, string name) => IO.lift(() => Optional(folder.GetText(name)));

    public static IO<Unit> WriteText(SettingsFolder folder, string name, string text) => IO.lift(() => { folder.SetText(name, text); });

    public static IO<Option<ReadOnlyMemory<byte>>> ReadBytes(SettingsFolder folder, string name)
        => IO.lift(() => Optional(folder.GetBytes(name)).Map(static bytes => (ReadOnlyMemory<byte>)bytes));

    public static IO<Unit> WriteBytes(SettingsFolder folder, string name, ReadOnlyMemory<byte> data) => IO.lift(() => { folder.SetBytes(name, data.ToArray()); });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PreferenceEntry {
    public static Settings.Setting<T> Setting<T>(
        string name,
        SettingsFile file,
        T fallback,
        Nomen nomen,
        Option<Func<T, T>> validate = default,
        Option<Func<bool>> enabled = default,
        Option<double> minimum = default,
        Option<double> maximum = default,
        Option<int> decimals = default,
        Option<string> unit = default,
        Settings.PathKind pathKind = Settings.PathKind.None,
        Seq<Settings.Choice<T>> choices = default,
        Option<Func<Seq<Settings.Choice<T>>>> choiceSource = default,
        Option<Action<Settings.Setting<T>>> configure = default) {
        Settings.Setting<T> setting = new(name, file, fallback, validate.ValueUnsafe()) {
            Nomen = nomen,
            PathKind = pathKind,
            Choices = choices.IsEmpty ? null : [.. choices],
        };
        setting.Enabled = enabled.ValueUnsafe();
        setting.Minimum = minimum.IfNone(setting.Minimum);
        setting.Maximum = maximum.IfNone(setting.Maximum);
        setting.Decimals = decimals.IfNone(setting.Decimals);
        setting.Unit = unit.ValueUnsafe();
        setting.ChoiceSource = choiceSource.Map(source => (Func<Settings.Choice<T>[]>)(() => [.. source()])).ValueUnsafe();
        configure.Iter(apply => apply(setting));
        return setting;
    }

    public static Settings.Choice<T> Choice<T>(T value, string name, string info = "") => new(value, name, info);

    public static Settings.Choice<T> Choice<T>(T value, Nomen nomen) => new(value, nomen);

    public static Settings.Action Action(
        Nomen nomen,
        Action invoke,
        Option<Func<string>> status = default,
        Option<Func<bool>> enabled = default,
        Option<Action<Settings.Action>> configure = default) {
        Settings.Action action = new(nomen, invoke, status.ValueUnsafe());
        enabled.Iter(predicate => action.Enabled = predicate);
        configure.Iter(apply => apply(action));
        return action;
    }

    public static SectionPreview Preview(string chapter, string section, Func<IDocumentObject> factory, Option<int> height = default) {
        SectionPreview preview = new(chapter, section, factory);
        height.Iter(value => preview.Height = value);
        return preview;
    }
}

public static class GrasshopperSettings {

    // --- [SANDBOX]

    public static IO<bool> IsSandBox => IO.lift(static () => Settings.SandBox).OnMainThread;

    public static IO<Unit> SetSandBox(bool enabled)
        => IO.lift(() => { Settings.SandBox = enabled; }).OnMainThread;

    public static Preference<bool> AutoSandBox { get; } = GrasshopperPreferences.Setting(Settings.AutoSandBox);

    public static HostEvent<bool> SandBoxChanged { get; } = HostEvent.Of<EventHandler, EventArgs>(
            static handler => Settings.SandBoxChanged += handler,
            static handler => Settings.SandBoxChanged -= handler,
            static react => (_, args) => react(args))
        .Choose(static _ => Some(Settings.SandBox));

    // --- [APPEARANCE]

    public static IO<CanvasAppearanceMode> CanvasAppearance
        => IO.lift(static () => (CanvasAppearanceMode)Settings.CanvasAppearance.Value is var mode && Enum.IsDefined(mode)
            ? mode
            : CanvasAppearanceMode.FollowRhino).OnMainThread;

    public static IO<Unit> SetCanvasAppearance(CanvasAppearanceMode mode)
        => IO.lift(() => Fault.Unless(Enum.IsDefined(mode), RhinoReason.Invalid, mode))
            .Map(_ => ignore(Settings.CanvasAppearance.Value = (int)mode)).OnMainThread;

    public static IO<bool> IsCanvasDarkMode => IO.lift(static () => Settings.CanvasDarkMode).OnMainThread;

    public static HostEvent<bool> CanvasDarkModeChanged { get; } = new(
        nameof(Settings.CanvasDarkModeChanged),
        static deliver => IO.lift(static () => ignore(Settings.CanvasDarkMode)).OnMainThread
            >> HostEvent.Of<EventHandler, EventArgs>(
                static handler => Settings.CanvasDarkModeChanged += handler,
                static handler => Settings.CanvasDarkModeChanged -= handler,
                static react => (_, args) => react(args))
                .Subscribe(_ => deliver(Settings.CanvasDarkMode)));

    public static HostEvent<Unit> HostDarkModeChanged { get; } = new(
        nameof(Settings.DarkModeChanged),
        static deliver => IO.lift(static () => ignore(Settings.DarkMode)).OnMainThread
            >> HostEvent.Of<EventHandler, EventArgs>(
                static handler => Settings.DarkModeChanged += handler,
                static handler => Settings.DarkModeChanged -= handler,
                static react => (_, args) => react(args))
                .Subscribe(_ => deliver(unit)));
}
