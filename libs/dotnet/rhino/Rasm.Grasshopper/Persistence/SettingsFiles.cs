using System.Text.Json;
using System.Text.Json.Nodes;
using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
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
    private const string VersionField = "v";
    private const string DataField = "data";

    private static readonly AtomHashMap<string, WeakReference<SettingsStore>> s_stores = AtomHashMap<string, WeakReference<SettingsStore>>();

    private readonly SettingsFile _file;
    private readonly SemaphoreSlim _gate = new(1, 1);

    private SettingsStore(SettingsFile file) {
        _file = file;
        s_stores.AddOrUpdate(file.File, new WeakReference<SettingsStore>(this));
    }

    public SettingsFile File => _file;

    public string Location => _file.File;

    // --- [FACTORIES]

    public static SettingsStore InDefaultFolder(string name) => new(SettingsFile.InDefaultFolder(name));

    public static SettingsStore At(FilePath path) => new(new SettingsFile(path.To()));

    public static SettingsStore FromFolder(SettingsFolder folder, string name) => new(folder.GetSettings(name));

    // --- [TYPED]

    public IO<Option<T>> Read<T>(
        string key,
        int version = 0,
        int minimumVersion = 0,
        Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull
        => ReadEnvelope<T>(key, version, minimumVersion, migrations).Map(static envelope => envelope.Present);

    public IO<Rasm.Data.Envelope<T, JsonNode>> ReadEnvelope<T>(
        string key,
        int version = 0,
        int minimumVersion = 0,
        Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull
        => Serialized(IO.lift(() =>
            from valid in Validated(key, version, minimumVersion)
            let raw = _file.Get(key, string.Empty)
            from envelope in string.IsNullOrEmpty(raw)
                ? Fin.Succ<Rasm.Data.Envelope<T, JsonNode>>(new Rasm.Data.Envelope<T, JsonNode>.Absent())
                : from parsed in ParseEnvelope(key, raw)
                  from payload in Optional(parsed.Object[DataField]).ToFin(Fault.Of(RhinoReason.Unreadable, (key, Field: DataField)))
                  from decoded in Rasm.Data.Document.Decode(
                      payload,
                      node => {
                          int needed = version - parsed.Version;
                          return Fault.Unless(needed <= migrations.Count, RhinoReason.Unreadable,
                                  (key, Stored: parsed.Version, Current: version, Migrations: migrations.Count))
                              .Bind(_ => needed is 0
                                  ? Fin.Succ(node)
                                  : migrations.Skip(migrations.Count - needed).FoldM(node, static (current, step) => step(current)).As())
                              .Bind(migrated => DictionaryCodec.Decoded(key, () => JsonSerializer.Deserialize(migrated, DictionaryCodec.Info<T>())));
                      },
                      parsed.Version,
                      maximum: version,
                      minimum: minimumVersion)
                  select decoded
            select envelope));

    public IO<Unit> Write<T>(string key, T value, int version = 0) where T : notnull
        => Serialized(IO.lift(() =>
            from valid in Validated(key, version, 0)
            from allowed in Writable(key, version)
            from node in Try.lift(() => JsonSerializer.SerializeToNode(value, DictionaryCodec.Info<T>())).Run()
                .MapFail(error => Fault.Of(RhinoReason.Invalid, key, inner: error))
                .Bind(held => Optional(held).ToFin(Fault.Of(RhinoReason.Invalid, key)))
            let encoded = new JsonObject { [VersionField] = version, [DataField] = node }.ToJsonString(DictionaryCodec.Options)
            select fun(() => {
                _file.Set(key, encoded);
                if (!Settings.SandBox)
                    _file.TrySaveSettingsToFile();
            })()));

    public IO<Unit> Remove(string key, int version = 0)
        => Serialized(IO.lift(() =>
            from valid in Validated(key, version, 0)
            from allowed in Writable(key, version)
            select fun(() => {
                if (_file.Node.HasItem(key))
                    _file.Node.RemoveItem(key);

                if (!Settings.SandBox)
                    _file.TrySaveSettingsToFile();
            })()));

    // --- [LIFECYCLE]

    public IO<bool> Save() => Serialized(IO.lift(() => !Settings.SandBox && _file.TrySaveSettingsToFile()));

    public IO<bool> Reload() => Serialized(IO.lift(() => _file.TryLoadSettingsFromFile()));

    public IO<Unit> Clear() => Serialized(IO.lift(() => { _file.Clear(); }));

    public IO<bool> Rename(string oldName, string newName) => Serialized(IO.lift(() => _file.Rename(oldName, newName)));

    public SoftReloadStep ReloadStep(string? name = null)
        => new(name ?? $"gh2.settings:{Path.GetFileNameWithoutExtension(_file.File)}", Reload().Map(unit));

    public IO<Unit> RegisterSoftReload(string? name = null) => PlugInReload.RegisterSoft(ReloadStep(name));

    public static IO<Unit> SaveAllPending()
        => ActiveStores().MapM(static store => store.Save()).Map(unit);

    public static IO<Unit> ReloadAll()
        => ActiveStores().MapM(static store => store.Reload()).Map(unit);

    public static IO<Unit> RegisterSoftReloadAll(string name = "gh2.settings")
        => PlugInReload.RegisterSoft(new SoftReloadStep(name, ReloadAll()));

    public void Dispose() {
        s_stores.Remove(_file.File);
        _gate.Dispose();
    }

    // --- [FOLDERS]

    public static SettingsFolder OpenFolder(string relative) => new(relative);

    public static IO<Seq<string>> FileNames(SettingsFolder folder, string pattern = "*")
        => IO.lift(() => toSeq(folder.FileNames(pattern)).Strict());

    public static IO<Option<string>> ReadText(SettingsFolder folder, string name)
        => IO.lift(() => Optional(folder.GetText(name)));

    public static IO<Unit> WriteText(SettingsFolder folder, string name, string text)
        => IO.lift(() => { folder.SetText(name, text); });

    public static IO<Option<ReadOnlyMemory<byte>>> ReadBytes(SettingsFolder folder, string name)
        => IO.lift(() => Optional(folder.GetBytes(name)).Map(static bytes => (ReadOnlyMemory<byte>)bytes));

    public static IO<Unit> WriteBytes(SettingsFolder folder, string name, ReadOnlyMemory<byte> data)
        => IO.lift(() => { folder.SetBytes(name, data.ToArray()); });

    // --- [INTERNAL]

    private IO<T> Serialized<T>(IO<T> body)
        => Scopes.Acquired(
                IO.liftAsync(env => _gate.WaitAsync(env.Token).ToUnit()),
                _ => IO.lift(() => { _gate.Release(); }))
            .Bind(_ => body)
            .Bracket();

    private static Seq<SettingsStore> ActiveStores()
        => toSeq(s_stores.Values)
            .Choose(static reference => reference.TryGetTarget(out SettingsStore? store) ? Some(store) : None)
            .Strict();

    private static Fin<Unit> Validated(string key, int version, int minimumVersion)
        => Fault.Unless(
            !string.IsNullOrWhiteSpace(key) && minimumVersion >= 0 && version >= minimumVersion,
            RhinoReason.Invalid,
            (key, version, minimumVersion));

    private static Fin<(int Version, JsonObject Object)> ParseEnvelope(string key, string raw)
        => DictionaryCodec.Decoded(key, () => JsonNode.Parse(raw))
            .Bind(node => node is JsonObject envelope
                && envelope[VersionField] is JsonValue versionNode
                && versionNode.TryGetValue(out int storedVersion)
                ? Fin.Succ((storedVersion, envelope))
                : Fault.Of(RhinoReason.Unreadable, key));

    private Fin<Unit> Writable(string key, int version)
        => _file.Get(key, string.Empty) is not { Length: > 0 } raw
            ? unit
            : ParseEnvelope(key, raw).Bind(parsed => Fault.Unless(
                parsed.Version <= version,
                RhinoReason.Unreadable,
                (key, Stored: parsed.Version, Current: version)));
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
        };
        enabled.Iter(predicate => setting.Enabled = predicate);
        minimum.Iter(value => setting.Minimum = value);
        maximum.Iter(value => setting.Maximum = value);
        decimals.Iter(value => setting.Decimals = value);
        unit.Iter(value => setting.Unit = value);
        if (pathKind is not Settings.PathKind.None)
            setting.PathKind = pathKind;

        if (!choices.IsEmpty)
            setting.Choices = [.. choices];

        choiceSource.Iter(source => setting.ChoiceSource = () => [.. source()]);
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
        => IO.lift(static () => Settings.CanvasAppearance.Value switch {
            1 => CanvasAppearanceMode.Light,
            2 => CanvasAppearanceMode.Dark,
            _ => CanvasAppearanceMode.FollowRhino,
        }).OnMainThread;

    public static IO<Unit> SetCanvasAppearance(CanvasAppearanceMode mode)
        => IO.lift(() => {
            Settings.CanvasAppearance.Value = mode switch {
                CanvasAppearanceMode.FollowRhino => 0,
                CanvasAppearanceMode.Light => 1,
                CanvasAppearanceMode.Dark => 2,
            };
        }).OnMainThread;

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
        static deliver => IO.lift(static () => ignore(Settings.CanvasDarkMode)).OnMainThread
            >> HostEvent.Of<EventHandler, EventArgs>(
                static handler => Settings.DarkModeChanged += handler,
                static handler => Settings.DarkModeChanged -= handler,
                static react => (_, args) => react(args))
                .Subscribe(_ => deliver(unit)));
}
