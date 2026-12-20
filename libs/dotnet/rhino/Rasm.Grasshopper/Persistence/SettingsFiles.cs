using System.Runtime.CompilerServices;
using System.Text.Json.Nodes;
using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using GrasshopperIO.DataBase;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Settings;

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
        => Serialized(file => StoredJson.Open(key, version, minimumVersion, name => file.Get(name, "")).Bind(format => format.Read<T>(migrations)));

    public IO<Unit> Write<T>(string key, T value, int version = 0) where T : notnull
        => Change(key, version, 0, format => format.Encode(value).Map(Some));

    public IO<Unit> Modify<T>(string key, Func<Option<T>, Fin<Option<T>>> edit, int version = 0, int minimumVersion = 0,
        Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull
        => Change(key, version, minimumVersion, format => format.Modified(migrations, edit));

    public IO<Envelope<ReadOnlyMemory<byte>, JsonNode>> ReadBytesEnvelope(string key, int version = 0, int minimumVersion = 0)
        => Serialized(file => StoredJson.Open(key, version, minimumVersion, name => file.Get(name, "")).Bind(static format => format.Bytes));

    public IO<Option<ReadOnlyMemory<byte>>> ReadBytes(string key, int version = 0, int minimumVersion = 0)
        => ReadBytesEnvelope(key, version, minimumVersion).Map(static envelope => envelope.Present);

    public IO<Unit> WriteBytes(string key, ReadOnlyMemory<byte> bytes, int version = 0)
        => Change(key, version, 0, format => format.EncodeBytes(bytes).Map(Some));

    public IO<Unit> Remove(string key, int version = 0)
        => Change(key, version, 0, static _ => Option<string>.None);

    private IO<Unit> Change(string key, int version, int minimum, Func<StoredJson, Fin<Option<string>>> edit)
        => Serialized(file => StoredJson.Open(key, version, minimum, name => file.Get(name, ""))
            .Bind(format => format.Changed(edit)).Bind(next => Commit(file,
                () => Put(file.Node, key, next.Map(static Value (text) => text)).Return(anything: true), key)).Map(static _ => unit));

    private static Unit Put(Node node, string key, Option<Value> value)
        => value.Match(Some: item => node.ReplaceItem(new Item(key, item)), None: () => node.RemoveItem(key));

    private static Fin<bool> Commit(SettingsFile file, Func<bool> edit, params Seq<string> keys) {
        Node node = file.Node;
        Seq<(string Key, Option<Value> Value)> prior = keys.Map(key => (key, Optional(node.FindItem(key)))).Strict();
        return Try.lift(() => edit() ? Save(file).Map(static _ => true) : false).Run()
            .MapFail(error => (ReferenceEquals(node, file.Node)
                ? prior.Iter(item => Put(node, item.Key, item.Value))
                : Restored(node, file.Node)).Return(error));
    }

    private static Unit Restored(Node prior, Node current) {
        _ = toSeq(prior.Items).Iter(current.AddItem);
        return toSeq(prior.Nodes).Iter(current.AddNode);
    }

    // --- [LIFECYCLE]

    public IO<bool> Save() => Serialized(static file => Fin.Succ(file.TrySaveSettingsToFile()));

    public IO<bool> Reload() => Serialized(static file => Fin.Succ(Loaded(file)));

    public IO<Unit> Clear() => Serialized(static file => Commit(file, () => {
        file.Clear();
        return true;
    }).Map(static _ => unit));

    public IO<bool> Rename(string oldName, string newName)
        => Serialized(file => (GrasshopperIO.Name)oldName == (GrasshopperIO.Name)newName
            ? false
            : Commit(file, () => file.Rename(oldName, newName), oldName, newName));

    public SoftReloadStep ReloadStep(string? name = null) => new(name ?? $"gh2.settings:{Path.GetFileNameWithoutExtension(Location)}", Serialized(Reload));

    public IO<Unit> RegisterSoftReload(string? name = null) => PlugInReload.RegisterSoft(ReloadStep(name));

    public static IO<Unit> SaveAllPending() => All(Save);

    public static IO<Unit> ReloadAll() => All(Reload);

    public static IO<Unit> RegisterSoftReloadAll(string name = "gh2.settings") => PlugInReload.RegisterSoft(new SoftReloadStep(name, ReloadAll()));

    public void Dispose() => ignore(_shared.Use(_ => s_open.Remove(this)));

    private IO<T> Serialized<T>(Func<SettingsFile, Fin<T>> action)
        => IO.lift(() => _shared.Use<Fin<T>>(file => s_open.TryGetValue(this, out _) ? action(file) : Fault.Of(RhinoReason.Unavailable, Location)));

    private static Fin<Unit> Save(SettingsFile file)
        => Fault.Unless(file.TrySaveSettingsToFile() || Settings.SandBox, RhinoReason.Unwritable, file.File);

    private static Fin<Unit> Reload(SettingsFile file)
        => Fault.Unless(Loaded(file) || !System.IO.File.Exists(file.File), RhinoReason.Unreadable, file.File);

    private static bool Loaded(SettingsFile file) {
        Node prior = file.Node;
        return file.TryLoadSettingsFromFile() switch {
            false when System.IO.File.Exists(file.File) => Restored(prior, file.Node).Return(anything: false),
            var loaded => loaded,
        };
    }

    private static IO<Unit> All(Func<SettingsFile, Fin<Unit>> action)
        => IO.lift(static () => toSeq(s_open.GroupBy(static pair => pair.Value, static pair => pair.Key)).Strict())
            .Bind(groups => Calls.Each(groups.Map(handles => IO.lift(() => handles.Key.Use(file =>
                handles.Any(static handle => s_open.TryGetValue(handle, out _)) ? action(file) : unit)))).Map(static _ => unit));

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
