using System.Collections.Generic;
using System.Drawing;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json.Nodes;
using LanguageExt.ClassInstances;
using Microsoft.Extensions.Configuration;
using NodaTime;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Digests;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rhino;
using Rhino.Commands;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

internal delegate bool SettingRead<T>(SettingValue entry, bool isDefault, out T? value);

internal sealed record SettingAccess<T>(
    Type NativeType, Func<SettingValue, bool, Fin<Option<T>>> Read,
    Action<SettingValue, bool, T> Write, Action<PersistentSettings, string, Func<T, bool>> Guard) where T : notnull {
    internal Func<SettingValue, Fin<Seq<(Key Setting, Error Reason)>>> Refused { get; init; } = static _ => Fin.Succ(Seq<(Key Setting, Error Reason)>());

    internal SettingValue? Find(PersistentSettings settings, string name) => settings.TryGetSettingsValue(NativeType, name, legacyKeyList: null);

    internal Fin<Option<T>> ReadFrom(PersistentSettings settings, string name, bool rest = false)
        => Find(settings, name) is { } entry
            ? Read(entry, rest).Bind(found => rest || found.IsSome ? found : Read(entry, true))
            : Option<T>.None;
}

internal closed record SettingsRoot {
    public sealed record ApplicationNode : SettingsRoot;

    public sealed record PlugInNode(Guid Id) : SettingsRoot;

    public sealed record CommandNode(Command Command) : SettingsRoot;

    public sealed record WindowPositionNode(Guid Id) : SettingsRoot;

    public sealed record SkinNode(Skin Skin) : SettingsRoot;

    internal Fin<PersistentSettings> Settings
        => this switch {
            ApplicationNode => PersistentSettings.RhinoAppSettings,
            PlugInNode { Id: var id } => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Invalid, this)).Map(PersistentSettings.FromPlugInId),
            CommandNode { Command: var command } => Conversions.Required(command.Settings, subject: this),
            WindowPositionNode => Owner.ToFin(Fault.Of(RhinoReason.Missing, this)).Bind(plugIn => Conversions.Required(plugIn.WindowPositionSettings, subject: this)),
            SkinNode { Skin: var skin } => Conversions.Required(skin.Settings, subject: this),
        };

    internal Option<PlugIn> Owner
        => this switch {
            ApplicationNode => Optional(PlugIn.Find(RhinoApp.CurrentRhinoId)),
            PlugInNode plugIn => Optional(PlugIn.Find(plugIn.Id)),
            WindowPositionNode window => Optional(PlugIn.Find(window.Id)),
            CommandNode { Command: var command } => Optional(command.PlugIn),
            SkinNode => None,
        };
}

public sealed record SettingsNode : StoreAddress, IConfigurationSource {
    internal const char ScopeSeparator = '/';

    internal SettingsNode(SettingsRoot root) => Root = root;

    internal SettingsRoot Root { get; }

    public Seq<string> Path { get; private init; }

    public bool Hidden { get; init; }

    public static SettingsNode Application { get; } = new(new SettingsRoot.ApplicationNode());

    public static SettingsNode Options => Application.Child(nameof(Options));

    public static SettingsNode Of(Guid plugIn) => new(new SettingsRoot.PlugInNode(plugIn));

    public static SettingsNode Of(Command command) => new(new SettingsRoot.CommandNode(command));

    public static SettingsNode Of(Skin skin) => new(new SettingsRoot.SkinNode(skin));

    public static SettingsNode WindowPositions(Guid plugIn) => new(new SettingsRoot.WindowPositionNode(plugIn));

    public static Fin<SettingsNode> Current => Session.Current.Bind(For);

    internal static Fin<SettingsNode> For(HostSession owner) => owner.PlugIn.Bind(_ => owner.Product).Map(Of);

    public string Scope => string.Join(ScopeSeparator, Path);

    public SettingsNode Child(string key) => this with { Path = Path.Add(key) };

    public IO<Option<PersistentSettings>> Existing => IO.lift(() => Root.Settings.Map(root => Find(root, Path))).OnMainThread;

    public IO<PersistentSettings> Created => IO.lift(() => Root.Settings.Map(root => Create(root, Path))).OnMainThread;

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => IO.lift(() => Root.Settings.Map<StoreInterpreter>(settings => new SettingsInterpreter(now, this, settings,
            Conversions.Present(Root is SettingsRoot.ApplicationNode or SettingsRoot.SkinNode || Root.Owner.IsSome, Saved)))).OnMainThread;

    public IConfigurationProvider Build(IConfigurationBuilder builder) => new SettingsConfigurationProvider(this);

    internal static Option<PersistentSettings> Find(PersistentSettings root, Seq<string> path)
        => path.Fold(Some(root), static (held, key) => held.Bind(parent => parent.TryGetChild(key, out PersistentSettings child) ? Some(child) : None));

    internal static PersistentSettings Create(PersistentSettings root, Seq<string> path) => path.Fold(root, static (parent, key) => parent.AddChild(key));

    // --- [READS]

    public IO<Option<T>> Default<T>(Key key) where T : notnull {
        string name = key.Identifier;
        SettingAccess<T> access = SettingAccess.Of<T>(name, None);
        return Existing.Bind(found => IO.lift(() => found.Traverse(settings => access.ReadFrom(settings, name, rest: true)).As().Map(static value => value.Bind(identity)))).OnMainThread;
    }

    public IO<Seq<(string Key, Option<Type> Type)>> Keys
        => Existing.Map(static found => found.ToSeq()
            .Bind(static node => toSeq(node.Keys).Map(key => (Key: key, Type: node.TryGetSettingType(key, out Type type) ? Optional(type) : None)))
            .Strict()).OnMainThread;

    public IO<Seq<SettingsNode>> Children => Existing.Map(found => found.ToSeq().Bind(static node => toSeq(node.ChildKeys)).Map(Child).Strict()).OnMainThread;

    internal Preference<Option<T>> Stored<T>(
        string name, Option<T> fallback, Option<Func<T, bool>> rule, Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull {
        SettingAccess<T> access = SettingAccess.Of(name, fallback, migrations);
        ConditionalWeakTable<SettingValue, SettingValue> registered = [];
        IO<PersistentSettings> opened = fallback.Match(
            Some: value => Created.Map(settings => {
                SettingValue? existing = access.Find(settings, name);
                return registered.GetValue(existing ?? settings.GetValue(name, access.NativeType), entry => {
                    rule.Iter(accept => access.Guard(settings, name, accept));
                    access.Write(entry, true, value);
                    if (existing is null && typeof(T) == typeof(string))
                        entry.SetValue(isDefault: false, entry.GetValue(isDefault: true), setChangedFlag: false);
                    Conceal(settings, name);
                    return entry;
                }).Parent;
            }),
            None: () => Created);
        IO<Option<PersistentSettings>> read = fallback.IsSome ? opened.Map(static settings => Some(settings)) : Existing;
        return new(
            read.Bind(found => IO.lift(() => found.Traverse(settings => access.ReadFrom(settings, name)).As().Map(static value => value.Bind(identity)))).OnMainThread,
            value => opened.Bind(settings => Write(settings, name, access, value)).OnMainThread,
            Saved,
            refused: Some(read.Bind(found => IO.lift(() => found.Bind(settings => Optional(access.Find(settings, name))).Traverse(entry => access.Refused(entry)).As()
                .Map(static held => held.IfNone([])))).OnMainThread));
    }

    // --- [WRITES]

    private void Conceal(PersistentSettings settings, string name) {
        if (Hidden)
            settings.HideSettingFromUserInterface(name);
    }

    private IO<Unit> Write<T>(PersistentSettings settings, string name, SettingAccess<T> access, Option<T> value) where T : notnull {
        IO<Unit> stored = value.Match(
            Some: held => from entry in IO.lift(() => settings.GetValue(name, access.NativeType))
                          from put in IO.lift(() => access.Write(entry, false, held))
                          from read in IO.lift(() => access.Read(entry, false))
                          from landed in IO.lift(Fault.Unless(read.Exists(actual => Preference.Same(actual, held)), RhinoReason.Invalid, name))
                          from concealed in IO.lift(() => Conceal(settings, name))
                          select unit,
            None: () => IO.lift(() => settings.DeleteItem(name)) >>
                IO.lift(() => Fault.Unless(!settings.TryGetSettingType(name, out _), RhinoReason.Unwritable, name)));
        return from writable in IO.lift(() => Fault.Unless(!ReadOnly(settings, name), RhinoReason.Unwritable, name))
               from written in stored
               from saved in Notify
               select unit;
    }

    public IO<Unit> Delete(string key)
        => Existing.Bind(found => found.Filter(node => node.TryGetChild(key, out _)).Traverse(node =>
                from deleted in IO.lift(() => node.DeleteChild(key))
                from absent in IO.lift(() => Fault.Unless(!node.TryGetChild(key, out _), RhinoReason.Unwritable, key))
                from saved in Notify
                select unit).As()).Map(unit).OnMainThread;

    internal static bool ReadOnly(PersistentSettings settings, string key) => settings.TryGetSettingIsReadOnly(key, out bool locked) && locked;

    internal IO<Unit> Notify
        => Root switch {
            SettingsRoot.SkinNode skin => Changes(skin.Skin).SwapIO(static count => unchecked(count + 1)).Map(unit),
            SettingsRoot.ApplicationNode or SettingsRoot.PlugInNode or SettingsRoot.CommandNode or SettingsRoot.WindowPositionNode =>
                IO.lift(static () => PlugIn.FlushSettingsSavedQueue()).OnMainThread,
        };

    // --- [EVENTS]

    private static readonly ConditionalWeakTable<Skin, Atom<uint>> s_skinChanges = [];

    private static Atom<uint> Changes(Skin skin) => s_skinChanges.GetValue(skin, static _ => Atom(0u));

    public HostEvent<Unit> Saved => Root is SettingsRoot.SkinNode skin ? HostEvent.Of(Changes(skin.Skin)).Signal() : Saves.Signal();

    public HostEvent<PersistentSettingsSavedEventArgs> SavedByAnotherRhino => Saves.Choose(static args => Conversions.Present(!args.SavedByThisRhino, args));

    private HostEvent<PersistentSettingsSavedEventArgs> Saves
        => Root switch {
            SettingsRoot.ApplicationNode => HostEvent.Of<PersistentSettingsSavedEventArgs>(
                static handler => RhinoApp.SettingsSaved += handler, static handler => RhinoApp.SettingsSaved -= handler),
            SettingsRoot.SkinNode => HostEvent.Empty<PersistentSettingsSavedEventArgs>(),
            SettingsRoot.PlugInNode or SettingsRoot.CommandNode or SettingsRoot.WindowPositionNode => new(
                $"{Root}.{nameof(PlugIn.SettingsSaved)}",
                deliver => IO.lift(() => Root.Owner.ToFin(Fault.Of(RhinoReason.Missing, Root))).Bind(plugIn =>
                    HostEvent.Of<PersistentSettingsSavedEventArgs>(handler => plugIn.SettingsSaved += handler, handler => plugIn.SettingsSaved -= handler).Subscribe(deliver))),
        };
}

internal sealed class SettingsConfigurationProvider : ConfigurationProvider, IDisposable {
    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private readonly SettingsNode _node;

    internal SettingsConfigurationProvider(SettingsNode node) {
        _node = node;
        ignore(node.Saved.Within(_ => IO.lift(() => {
            Load();
            OnReload();
        })).Run(_scope));
    }

    public override void Load()
        => Data = _node.Existing.Map(static found => new Dictionary<string, string?>(
            HashMap<EqStringOrdinalIgnoreCase, string, string?>().AddOrUpdateRange(found.ToSeq().Bind(static settings => Rows(settings, []))),
            StringComparer.OrdinalIgnoreCase)).OnMainThread.Run(_scope);

    public void Dispose() => _scope.Dispose();

    private static Seq<(string Key, string? Value)> Rows(PersistentSettings settings, Seq<string> path)
        => toSeq(settings.Keys)
            .Choose(key => settings.TryGetString(key, out string value) ? Some((Key: ConfigurationPath.Combine(path.Add(key)), Value: (string?)value)) : None)
            + toSeq(settings.ChildKeys).Choose(key => Conversions.Present(settings.TryGetChild(key, out PersistentSettings child), (Key: key, Child: child)))
                .Bind(row => Rows(row.Child, path.Add(row.Key)));
}

internal sealed class SettingsInterpreter(IO<Instant> now, SettingsNode address, PersistentSettings settings, Option<HostEvent<Unit>> changed) : StoreInterpreter(now) {
    private static readonly UTF8Encoding s_utf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    protected override StoreCapabilities Capabilities
        => StoreCapabilities.Values | (changed.IsSome ? StoreCapabilities.Watch : StoreCapabilities.None);

    protected override Fin<Execution<Option<(EncodedBytes Value, Revision Revision)>>> GetValue(string keyspace, string key)
        => Execution.Direct(IO.lift(() => SettingsNode.Find(settings, Segments(keyspace))
                .Bind(node => node.TryGetString(key, out string text) && text is not null ? Some(Encoding.UTF8.GetBytes(text)) : None)
                .Map(static bytes => (Value: new EncodedBytes(CodecKind.Json, bytes), Revision: Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, bytes)))))
            .OnMainThread);

    protected override Fin<Execution<Revision>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => from supported in Fault.Unless(when.IsNone && expiry.IsNone && value.Kind == CodecKind.Json,
               StorageReason.Unsupported, (address, Keyspace: keyspace, Key: key, When: when, Expiry: expiry, Content: value.Kind))
           from text in Try.lift(() => s_utf8.GetString(value.Bytes.Span)).Run()
               .MapFail(error => Fault.Of(StorageReason.Unreadable, (keyspace, key), inner: error))
           select Execution.Direct(Written(keyspace, key, text).OnMainThread
               .Map(_ => Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, value.Bytes.Span))));

    protected override Fin<Execution<bool>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => Fault.Unless(when.IsNone, StorageReason.Unsupported, (address, Keyspace: keyspace, Key: key, Precondition: when))
            .Map(_ => Execution.Direct(IO.lift(() => SettingsNode.Find(settings, Segments(keyspace)).Filter(node => node.TryGetSettingType(key, out Type _)))
                .Bind(found => found.Traverse(node =>
                    from writable in Writable(node, keyspace, key)
                    from deleted in IO.lift(() => node.DeleteItem(key))
                    from absent in IO.lift(() => Fault.Unless(!node.TryGetSettingType(key, out Type _), StorageReason.AccessDenied, (address, keyspace, key)))
                    from saved in address.Notify
                    select unit).As())
                .Map(static removed => removed.IsSome).OnMainThread));

    protected override Fin<Execution<Seq<string>>> ScanValues(string keyspace, Page page)
        => Execution.Direct(IO.lift(() => SettingsNode.Find(settings, Segments(keyspace))
            .Map(node => page.Over(node.Keys, identity)).IfNone(Seq<string>())).OnMainThread);

    private IO<Unit> Writable(PersistentSettings node, string keyspace, string key)
        => IO.lift(() => Fault.Unless(!SettingsNode.ReadOnly(node, key), StorageReason.AccessDenied, (address, keyspace, key)));

    private IO<Unit> Written(string keyspace, string key, string text)
        => from node in IO.lift(() => SettingsNode.Create(settings, Segments(keyspace)))
           from writable in Writable(node, keyspace, key)
           from written in IO.lift(() => node.SetString(key, text))
           from landed in IO.lift(() => Fault.Unless(
               node.TryGetString(key, out string held) && string.Equals(held, text, StringComparison.Ordinal), StorageReason.Invalid, (address, keyspace, key)))
           from saved in address.Notify
           select landed;

    private Seq<string> Segments(string keyspace) => address.Path + toSeq(keyspace.Split(SettingsNode.ScopeSeparator, StringSplitOptions.RemoveEmptyEntries));

    protected override Fin<Execution<WatchSubscription>> OpenWatch(string channel, Option<string> prefix)
        => changed.Match<Fin<Execution<WatchSubscription>>>(
            Some: saved => Execution.Direct(WatchSubscription.FromEvents<Unit>(channel, prefix,
                deliver => saved.Subscribe(_ => deliver(None)).Map(static _ => unitIO),
                _ => Now.Map(at => new ChangeNotice(channel, "", ChangeKind.Invalidated, None, at)))),
            None: () => Fault.Of(StorageReason.Unsupported, (address, Channel: channel)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SettingAccess {
    private static readonly SettingAccess<string> s_text = Native<string>(
        static (entry, rest, out value) => entry.TryGetString(rest, out value),
        static (entry, rest, value, rule) => entry.SetString(rest, value, rule, setChangedFlag: !rest));

    private static readonly FrozenDictionary<Type, object> s_types = new KeyValuePair<Type, object>[] {
        Typed<bool>(static (entry, rest, out value) => entry.TryGetBool(rest, out value),
            static (entry, rest, value, rule) => entry.SetBool(rest, value, rule, setChangedFlag: !rest)),
        Typed<byte>(static (entry, rest, out value) => entry.TryGetByte(rest, out value),
            static (entry, rest, value, rule) => entry.SetByte(rest, value, rule, setChangedFlag: !rest)),
        Typed<char>(static (entry, rest, out value) => entry.TryGetChar(rest, out value),
            static (entry, rest, value, rule) => entry.SetChar(rest, value, rule, setChangedFlag: !rest)),
        Typed<int>(static (entry, rest, out value) => entry.TryGetInteger(rest, out value),
            static (entry, rest, value, rule) => entry.SetInteger(rest, value, rule, setChangedFlag: !rest)),
        Typed<uint>(static (entry, rest, out value) => entry.TryGetUnsignedInteger(rest, out value),
            static (entry, rest, value, rule) => entry.SetUnsignedInteger(rest, value, rule, setChangedFlag: !rest)),
        Typed<double>(static (entry, rest, out value) => entry.TryGetDouble(rest, out value),
            static (entry, rest, value, rule) => entry.SetDouble(rest, value, rule, setChangedFlag: !rest)),
        KeyValuePair.Create<Type, object>(typeof(string), s_text),
        Typed<string[]>(static (entry, rest, out value) =>
            rest ? entry.Parent.TryGetDefault(entry.Name, out value) : entry.Parent.TryGetStringList(entry.Name, out value),
            static (entry, rest, value, rule) => entry.SetStringList(rest, value, rule, setChangedFlag: !rest)),
        Typed<KeyValuePair<string, string>[]>(static (entry, rest, out value) => entry.TryGetStringDictionary(rest, out value),
            static (entry, rest, value, rule) => entry.SetStringDictionary(rest, value, rule, setChangedFlag: !rest)),
        Typed<Guid>(static (entry, rest, out value) => entry.TryGetGuid(rest, out value),
            static (entry, rest, value, rule) => entry.SetGuid(rest, value, rule, setChangedFlag: !rest)),
        Typed<DateTime>(static (entry, rest, out value) => entry.TryGetDate(rest, out value),
            static (entry, rest, value, rule) => entry.SetDate(rest, value, rule, setChangedFlag: !rest)),
        Typed<Color>(static (entry, rest, out value) => entry.TryGetColor(rest, out value),
            static (entry, rest, value, rule) => entry.SetColor(rest, value, rule, setChangedFlag: !rest)),
        Typed<System.Drawing.Point>(static (entry, rest, out value) => entry.TryGetPoint(rest, out value),
            static (entry, rest, value, rule) => entry.SetPoint(rest, value, rule, setChangedFlag: !rest)),
        Typed<Point3d>(static (entry, rest, out value) => entry.TryGetPoint3d(rest, out value),
            static (entry, rest, value, rule) => entry.SetPoint3d(rest, value, rule, setChangedFlag: !rest)),
        Typed<Size>(static (entry, rest, out value) => entry.TryGetSize(rest, out value),
            static (entry, rest, value, rule) => entry.SetSize(rest, value, rule, setChangedFlag: !rest)),
        Typed<Rectangle>(static (entry, rest, out value) => entry.TryGetRectangle(rest, out value),
            static (entry, rest, value, rule) => entry.SetRectangle(rest, value, rule, setChangedFlag: !rest)),
    }.ToFrozenDictionary();

    public static SettingAccess<T> Of<T>(string name, Option<T> fallback, Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull
        => migrations.IsEmpty && s_types.GetValueOrDefault(typeof(T)) is SettingAccess<T> typed ? typed : Encoded(name, fallback, migrations);

    private static SettingAccess<T> Encoded<T>(string name, Option<T> fallback, Seq<Func<JsonNode, Fin<JsonNode>>> migrations) where T : notnull {
        bool plain = migrations.IsEmpty && typeof(T).IsEnum;
        return new(
            typeof(string),
            (entry, rest) => Found(entry, rest).Map(static found => found.Map(static read => read.State)),
            (entry, rest, value) => s_text.Write(entry, rest, plain
                ? Enum.Format(typeof(T), value, rest ? "D" : "G")
                : Preference.Encoded(name, value, rest ? None : s_text.Read(entry, false).IfFail(static _ => None), migrations)),
            (node, key, check) => s_text.Guard(node, key, text => Read(text).Exists(read => check(read.State)))) {
            Refused = entry => Found(entry, false).Map(static found => found.Map(static read => read.Refused).IfNone([])),
        };

        Fin<Option<(T State, Seq<(Key Setting, Error Reason)> Refused)>> Found(SettingValue entry, bool rest)
            => s_text.Read(entry, rest).Bind(found => found.Bind(Conversions.Present).Traverse(text => Read(text)).As());

        Fin<(T State, Seq<(Key Setting, Error Reason)> Refused)> Read(string text)
            => plain
                ? Enum.TryParse(typeof(T), text, out object? value)
                    ? Conversions.Cast<T>(value, name).Map(static held => (State: held, Refused: Seq<(Key Setting, Error Reason)>()))
                    : Fault.Of(RhinoReason.Unreadable, (name, text))
                : Preference.Decoded(name, fallback, text, migrations);
    }

    private static KeyValuePair<Type, object> Typed<T>(
        SettingRead<T> read, Action<SettingValue, bool, T, EventHandler<PersistentSettingsEventArgs<T>>?> write) where T : notnull
        => KeyValuePair.Create<Type, object>(typeof(T), Native(read, write));

    private static SettingAccess<T> Native<T>(
        SettingRead<T> read, Action<SettingValue, bool, T, EventHandler<PersistentSettingsEventArgs<T>>?> write) where T : notnull
        => new(typeof(T),
            (entry, rest) => read(entry, rest, out T? value) && value is not null ? Some(value)
                : string.IsNullOrEmpty(entry.GetValue(rest)) ? Option<T>.None : Fault.Of(RhinoReason.Unreadable, (entry.Name, typeof(T))),
            (entry, rest, value) => write(entry, rest, value, entry.Parent.GetValidator<T>(entry.Name)),
            static (node, key, check) => node.RegisterSettingsValidator<T>(key, (_, args) => args.Cancel = !check(args.NewValue)));
}
