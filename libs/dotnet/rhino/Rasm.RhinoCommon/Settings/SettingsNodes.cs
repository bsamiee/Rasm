using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;
using LanguageExt.ClassInstances;
using Microsoft.Extensions.Configuration;
using NodaTime;
using Rasm.Data;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Commands;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

internal delegate bool SettingRead<T>(PersistentSettings settings, string key, out T? value);

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SettingAccess<T>(
    Func<PersistentSettings, string, Fin<Option<T>>> Get,
    Func<PersistentSettings, string, Fin<Option<T>>> Default,
    Action<PersistentSettings, string, T> Set,
    Action<PersistentSettings, string, T>? SetDefault,
    Action<PersistentSettings, string, Func<T, bool>> Guard) where T : notnull {
    public Fin<Option<T>> Read(PersistentSettings settings, string name) => Get(settings, name).Bind(found => found.IsSome ? found : Default(settings, name));

    public void Register(PersistentSettings settings, string name, T fallback, Option<Func<T, bool>> rule, PreferenceSource.Node source) {
        rule.Iter(accept => Guard(settings, name, accept));
        SetDefault?.Invoke(settings, name, fallback);
        source.Conceal(settings, name);
    }
}

public closed record SettingsRoot {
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
            PlugInNode { Id: var id } => Optional(PlugIn.Find(id)),
            WindowPositionNode { Id: var id } => Optional(PlugIn.Find(id)),
            CommandNode { Command: var command } => Optional(command.PlugIn),
            SkinNode => None,
        };
}

public sealed record SettingsNode(SettingsRoot Root, Seq<string> Path = default) {

    // --- [NODES]

    internal const char ScopeSeparator = '/';

    public static SettingsNode Application { get; } = new(new SettingsRoot.ApplicationNode());

    public static Fin<SettingsNode> Current => Session.PlugIn.Bind(static _ => Session.Product).Map(static product => new SettingsNode(new SettingsRoot.PlugInNode(product)));

    public static SettingsNode Options => Application.Child(nameof(Options));

    public string Scope => string.Join(ScopeSeparator, Path);

    public SettingsNode Child(string key) => this with { Path = Path.Add(key) };

    public IO<Option<PersistentSettings>> Existing => IO.lift(() => Root.Settings.Map(root => Find(root, Path))).OnMainThread;

    public IO<PersistentSettings> Created => IO.lift(() => Root.Settings.Map(root => Create(root, Path))).OnMainThread;

    public IO<SettingsAddress> Address => IO.lift(() => Root.Settings.Map(settings => new SettingsAddress(settings, Root.Owner))).OnMainThread;

    internal static Option<PersistentSettings> Find(PersistentSettings root, Seq<string> path)
        => path.Fold(Some(root), static (held, key) => held.Bind(parent => parent.TryGetChild(key, out PersistentSettings child) ? Some(child) : None));

    internal static PersistentSettings Create(PersistentSettings root, Seq<string> path) => path.Fold(root, static (parent, key) => parent.AddChild(key));

    public IO<Unit> Delete(string key)
        => Existing.Bind(found => found.Filter(node => node.TryGetChild(key, out _)).Traverse(node =>
                from deleted in IO.lift(() => node.DeleteChild(key))
                from absent in IO.lift(() => Fault.Unless(!node.TryGetChild(key, out _), RhinoReason.Unwritable, key))
                from saved in Notify
                select unit).As()).Map(unit).OnMainThread;

    // --- [READS]

    public IO<Option<T>> Default<T>(Key key) where T : notnull {
        string name = key.Identifier;
        SettingAccess<T> access = SettingAccess.Of(text => Preference.Decoded<T>(name, None, text));
        return Existing.Bind(found => IO.lift(() => found.Traverse(settings => access.Default(settings, name)).As().Map(static value => value.Bind(identity)))).OnMainThread;
    }

    public IO<Seq<(string Key, Option<Type> Type)>> Keys
        => Existing.Map(static found => found.ToSeq()
            .Bind(static node => toSeq(node.Keys).Map(key => (Key: key, Type: node.TryGetSettingType(key, out Type type) ? Optional(type) : None)))
            .Strict()).OnMainThread;

    public IO<Seq<SettingsNode>> Children => Existing.Map(found => found.ToSeq().Bind(static node => toSeq(node.ChildKeys)).Map(Child).Strict()).OnMainThread;

    // --- [WRITES]

    internal IO<Unit> Write<T>(PersistentSettings settings, string name, SettingAccess<T> access, Option<T> value, PreferenceSource.Node source) where T : notnull {
        IO<Unit> stored = value.Match(
            Some: held => from put in IO.lift(() => access.Set(settings, name, held))
                          from read in IO.lift(() => access.Get(settings, name))
                          from landed in IO.lift(Fault.Unless(read.Exists(actual => Preference.Same(actual, held)), RhinoReason.Invalid, name))
                          from concealed in IO.lift(() => source.Conceal(settings, name))
                          select unit,
            None: () => IO.lift(() => settings.DeleteItem(name)) >>
                IO.lift(() => Fault.Unless(!settings.TryGetSettingType(name, out _), RhinoReason.Unwritable, name)));
        return from writable in IO.lift(() => Fault.Unless(!ReadOnly(settings, name), RhinoReason.Unwritable, name))
               from written in stored
               from saved in Notify
               select unit;
    }

    internal static bool ReadOnly(PersistentSettings settings, string key) => settings.TryGetSettingIsReadOnly(key, out bool locked) && locked;

    private IO<Unit> Notify
        => Root switch {
            SettingsRoot.ApplicationNode => IO.lift(static () => PlugIn.FlushSettingsSavedQueue()).OnMainThread,
            SettingsRoot.SkinNode => s_skinWrites.SwapIO(static count => unchecked(count + 1)).Map(unit),
            SettingsRoot.PlugInNode or SettingsRoot.CommandNode or SettingsRoot.WindowPositionNode => unitIO,
        };

    // --- [EVENTS]

    private static readonly Atom<uint> s_skinWrites = Atom(0u);

    public HostEvent<Unit> Saved => Root is SettingsRoot.SkinNode ? HostEvent.Of(s_skinWrites).Signal() : Saves.Signal();

    public HostEvent<PersistentSettingsSavedEventArgs> SavedByAnotherRhino => Saves.Choose(static args => Conversions.Present(!args.SavedByThisRhino, args));

    private HostEvent<PersistentSettingsSavedEventArgs> Saves
        => Root switch {
            SettingsRoot.ApplicationNode => HostEvent.Of<PersistentSettingsSavedEventArgs>(
                static handler => add_SettingsSaved(owner: null, handler), static handler => remove_SettingsSaved(owner: null, handler)),
            SettingsRoot.SkinNode => HostEvent.Empty<PersistentSettingsSavedEventArgs>(),
            SettingsRoot.PlugInNode or SettingsRoot.CommandNode or SettingsRoot.WindowPositionNode => new(
                $"{Root}.{nameof(PlugIn.SettingsSaved)}",
                deliver => IO.lift(() => Root.Owner.ToFin(Fault.Of(RhinoReason.Missing, Root))).Bind(plugIn => SettingsAddress.Saves(plugIn).Subscribe(deliver))),
        };

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void add_SettingsSaved([UnsafeAccessorType("Rhino.RhinoApp, RhinoCommon")] object? owner, EventHandler<PersistentSettingsSavedEventArgs> value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void remove_SettingsSaved([UnsafeAccessorType("Rhino.RhinoApp, RhinoCommon")] object? owner, EventHandler<PersistentSettingsSavedEventArgs> value);
}

public sealed record SettingsAddress(PersistentSettings Settings, Option<PlugIn> Owner = default) : StoreAddress {
    internal static HostEvent<PersistentSettingsSavedEventArgs> Saves(PlugIn owner)
        => HostEvent.Of<PersistentSettingsSavedEventArgs>(handler => owner.SettingsSaved += handler, handler => owner.SettingsSaved -= handler);

    protected override IO<StoreInterpreter> Connect(IO<Instant> now) => IO.lift(StoreInterpreter () => new SettingsInterpreter(now, this));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class SettingsConfigurationProvider(SettingsNode node) : ConfigurationProvider {
    private readonly Atom<Option<HashMap<EqStringOrdinalIgnoreCase, string, string?>>> _snapshot =
        Atom<Option<HashMap<EqStringOrdinalIgnoreCase, string, string?>>>(None);

    internal IO<Unit> Refresh => node.Existing.Map(Snapshot).Bind(rows => _snapshot.SwapIO(_ => Some(rows))).Map(unit).OnMainThread;

    public override void Load() {
        HashMap<EqStringOrdinalIgnoreCase, string, string?> rows = _snapshot.Value.Match(
            Some: static held => held,
            None: () => HostUtils.RunningInRhino && RhinoApp.IsOnMainThread
                ? node.Root.Settings.Match(
                    Succ: root => {
                        HashMap<EqStringOrdinalIgnoreCase, string, string?> current = Snapshot(SettingsNode.Find(root, node.Path));
                        return _snapshot.Swap(_ => Some(current)).IfNone(current);
                    },
                    Fail: static _ => HashMap<EqStringOrdinalIgnoreCase, string, string?>())
                : HashMap<EqStringOrdinalIgnoreCase, string, string?>());
        Data = new Dictionary<string, string?>(rows.AsIterable().Select(static row => KeyValuePair.Create(row.Key, row.Value)), StringComparer.OrdinalIgnoreCase);
    }

    private static HashMap<EqStringOrdinalIgnoreCase, string, string?> Snapshot(Option<PersistentSettings> found)
        => found.Match(
            Some: static settings => HashMap<EqStringOrdinalIgnoreCase, string, string?>().AddOrUpdateRange(Rows(settings, [])),
            None: static () => HashMap<EqStringOrdinalIgnoreCase, string, string?>());

    private static Seq<(string Key, string? Value)> Rows(PersistentSettings settings, Seq<string> path)
        => toSeq(settings.Keys)
            .Choose(key => settings.TryGetString(key, out string value) ? Some((ConfigurationPath.Combine(path.Add(key)), (string?)value)) : None)
            + toSeq(settings.ChildKeys).Choose(key => Conversions.Present(settings.TryGetChild(key, out PersistentSettings child), (Key: key, Child: child)))
                .Bind(row => Rows(row.Child, path.Add(row.Key)));
}

internal sealed class SettingsInterpreter(IO<Instant> now, SettingsAddress address) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    protected override StoreCapabilities Capabilities
        => StoreCapabilities.Values | (address.Owner.IsSome ? StoreCapabilities.Watch | StoreCapabilities.ReadyWatch : StoreCapabilities.None);

    // --- [VALUES]

    protected override Fin<IO<IO<Option<(EncodedBytes Value, Revision Revision)>>>> GetValue(string keyspace, string key)
        => IO.lift(() => SettingsNode.Find(address.Settings, Segments(keyspace))
                .Bind(node => node.TryGetString(key, out string text) ? Some(Encoding.UTF8.GetBytes(text)) : None)
                .Map(static bytes => (Value: new EncodedBytes(CodecKind.Json, bytes), Revision: Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, bytes)))))
            .OnMainThread
            .Map(static found => IO.pure(found));

    protected override Fin<IO<IO<Revision>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => (when, expiry, value.Kind == CodecKind.Json) switch {
            ( { IsSome: true }, _, _) or (_, { IsSome: true }, _) or (_, _, false)
                => Fault.Of(DataReason.Unsupported, (address, Keyspace: keyspace, Key: key, When: when, Expiry: expiry, Content: value.Kind)),
            (_, _, true) => Written(keyspace, key, Encoding.UTF8.GetString(value.Bytes.Span)).OnMainThread
                .Map(_ => IO.pure(Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, value.Bytes.Span)))),
        };

    protected override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => when.Match<Fin<IO<IO<bool>>>>(
            Some: held => Fault.Of(DataReason.Unsupported, (address, Keyspace: keyspace, Key: key, Precondition: held)),
            None: () => IO.lift(() => SettingsNode.Find(address.Settings, Segments(keyspace)).Filter(node => node.TryGetSettingType(key, out _)))
                .Bind(found => found.Traverse(node =>
                    from writable in Writable(node, keyspace, key)
                    from deleted in IO.lift(() => node.DeleteItem(key))
                    from absent in IO.lift(() => Fault.Unless(!node.TryGetSettingType(key, out _), DataReason.AccessDenied, (address, keyspace, key)))
                    select unit).As())
                .OnMainThread
                .Map(static removed => IO.pure(removed.IsSome)));

    protected override Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Page page)
        => IO.lift(() => SettingsNode.Find(address.Settings, Segments(keyspace)).Map(node => page.Over(node.Keys, identity)).IfNone(Seq<string>()))
            .OnMainThread
            .Map(static keys => IO.pure(keys));

    private IO<Unit> Writable(PersistentSettings node, string keyspace, string key)
        => IO.lift(() => Fault.Unless(!SettingsNode.ReadOnly(node, key), DataReason.AccessDenied, (address, keyspace, key)));

    private IO<Unit> Written(string keyspace, string key, string text)
        => from node in IO.lift(() => SettingsNode.Create(address.Settings, Segments(keyspace)))
           from writable in Writable(node, keyspace, key)
           from written in IO.lift(() => node.SetString(key, text))
           from landed in IO.lift(() => Fault.Unless(
               node.TryGetString(key, out string held) && string.Equals(held, text, StringComparison.Ordinal), DataReason.Invalid, (address, keyspace, key)))
           select landed;

    private static Seq<string> Segments(string keyspace) => toSeq(keyspace.Split(SettingsNode.ScopeSeparator, StringSplitOptions.RemoveEmptyEntries));

    // --- [NOTICES]

    protected override Fin<IO<IO<WatchSubscription>>> OpenWatch(string channel, Option<string> prefix)
        => address.Owner.Match<Fin<IO<IO<WatchSubscription>>>>(
            Some: plugIn => WatchSubscription.FromSource(channel, prefix, SettingsAddress.Saves(plugIn).OpenFeed().Map(feed =>
                feed.Bind(_ => MonadIO.liftIO<Source, Instant>(Now).Map(at => new ChangeNotice(channel, "", ChangeKind.Invalidated, None, at)))))
                .Map(IO.pure),
            None: () => Fault.Of(DataReason.Unsupported, (address, Channel: channel)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SettingAccess {
    private static readonly TypeConverter s_points = TypeDescriptor.GetConverter(typeof(System.Drawing.Point));
    private static readonly FrozenDictionary<Type, object> s_types = new KeyValuePair<Type, object>[] {
        Typed<bool>(static (node, key, out value) => node.TryGetBool(key, out value), static (node, key, value) => node.SetBool(key, value),
            static (node, key, value) => node.SetDefault(key, value), static (node, key, out value) => node.TryGetDefault(key, out value)),
        Typed<byte>(static (node, key, out value) => node.TryGetByte(key, out value), static (node, key, value) => node.SetByte(key, value),
            static (node, key, value) => node.SetDefault(key, value), static (node, key, out value) => node.TryGetDefault(key, out value)),
        Typed<char>(static (node, key, out value) => node.TryGetChar(key, out value), static (node, key, value) => node.SetChar(key, value),
            static (node, key, value) => node.SetDefault(key, value), static (node, key, out value) => node.TryGetDefault(key, out value)),
        Typed<int>(static (node, key, out value) => node.TryGetInteger(key, out value), static (node, key, value) => node.SetInteger(key, value),
            static (node, key, value) => node.SetDefault(key, value), static (node, key, out value) => node.TryGetDefault(key, out value)),
        Typed<uint>(static (node, key, out value) => node.TryGetUnsignedInteger(key, out value), static (node, key, value) => node.SetUnsignedInteger(key, value)),
        Typed<double>(static (node, key, out value) => node.TryGetDouble(key, out value), static (node, key, value) => node.SetDouble(key, value),
            static (node, key, value) => node.SetDefault(key, value), static (node, key, out value) => node.TryGetDefault(key, out value)),
        Typed<string>(static (node, key, out value) => node.TryGetString(key, out value), static (node, key, value) => node.SetString(key, value),
            static (node, key, value) => node.SetDefault(key, value), static (node, key, out value) => node.TryGetDefault(key, out value)),
        Typed<string[]>(static (node, key, out value) => node.TryGetStringList(key, out value), static (node, key, value) => node.SetStringList(key, value),
            static (node, key, value) => node.SetDefault(key, value), static (node, key, out value) => node.TryGetDefault(key, out value)),
        Typed(static (node, key, out value) => node.TryGetStringDictionary(key, out value),
            static (node, key, value) => node.SetStringDictionary(key, value), static (node, key, value) => node.SetDefault(key, value),
            parseDefault: static text => Conversions.Present(PersistentSettingsConverter.TryParseStringDictionary(text, out KeyValuePair<string, string>[] pairs), pairs)),
        Typed(static (node, key, out value) => node.TryGetGuid(key, out value), static (node, key, value) => node.SetGuid(key, value),
            static (node, key, value) => node.SetDefault(key, value), parseDefault: static text => Conversions.Present(Guid.TryParse(text, out Guid id), id)),
        Typed<DateTime>(static (node, key, out value) => node.TryGetDate(key, out value), static (node, key, value) => node.SetDate(key, value),
            static (node, key, value) => node.SetDefault(key, value), static (node, key, out value) => node.TryGetDefault(key, out value)),
        Typed<Color>(static (node, key, out value) => node.TryGetColor(key, out value), static (node, key, value) => node.SetColor(key, value),
            static (node, key, value) => node.SetDefault(key, value), static (node, key, out value) => node.TryGetDefault(key, out value)),
        Typed(static (node, key, out value) => node.TryGetPoint(key, out value), static (node, key, value) => node.SetPoint(key, value),
            static (node, key, value) => node.SetDefault(key, value),
            parseDefault: static text => Conversions.Present(s_points.IsValid(text), text)
                .Bind(static held => Conversions.Cast<System.Drawing.Point>(s_points.ConvertFromInvariantString(held), held).ToOption())),
        Typed<Point3d>(static (node, key, out value) => node.TryGetPoint3d(key, out value), static (node, key, value) => node.SetPoint3d(key, value),
            static (node, key, value) => node.SetDefault(key, value), static (node, key, out value) => node.TryGetDefault(key, out value)),
        Typed<Size>(static (node, key, out value) => node.TryGetSize(key, out value), static (node, key, value) => node.SetSize(key, value),
            static (node, key, value) => node.SetDefault(key, value), static (node, key, out value) => node.TryGetDefault(key, out value)),
        Typed<Rectangle>(static (node, key, out value) => node.TryGetRectangle(key, out value), static (node, key, value) => node.SetRectangle(key, value),
            static (node, key, value) => node.SetDefault(key, value), static (node, key, out value) => node.TryGetDefault(key, out value)),
    }.ToFrozenDictionary();

    public static SettingAccess<T> Of<T>(Func<string, Fin<T>> decode) where T : notnull
        => (s_types.GetValueOrDefault(typeof(T)), typeof(T).IsEnum) switch {
            (SettingAccess<T> typed, _) => typed,
            (_, true) => new(
                static (node, key) => Text(node.TryGetString(key, out string text) ? text : null, Enumerated<T>(key)),
                static (node, key) => Text(node.TryGetDefault(key, out string text) ? text : null, Enumerated<T>(key)),
                static (node, key, value) => node.SetString(key, Enum.Format(typeof(T), value, "G")),
                static (node, key, value) => node.SetDefault(key, Enum.Format(typeof(T), value, "D")),
                static (node, key, check) => node.RegisterSettingsValidator<string>(key, (_, args) => args.Cancel = !Enumerated<T>(key)(args.NewValue).Exists(check))),
            _ => new(
                (node, key) => Text(node.TryGetString(key, out string value) ? value : null, decode),
                (node, key) => Text(node.TryGetDefault(key, out string value) ? value : null, decode),
                static (node, key, value) => node.SetString(key, JsonSerializer.Serialize(value, DictionaryCodec.Options)),
                static (node, key, value) => node.SetDefault(key, JsonSerializer.Serialize(value, DictionaryCodec.Options)),
                (node, key, check) => node.RegisterSettingsValidator<string>(key, (_, args) => args.Cancel = !decode(args.NewValue).Exists(check))),
        };

    private static Fin<Option<T>> Text<T>(string? value, Func<string, Fin<T>> decode) => Conversions.Present(value).Traverse(decode).As();

    private static Func<string, Fin<T>> Enumerated<T>(string key) where T : notnull
        => text => Enum.TryParse(typeof(T), text, out object? value) ? Conversions.Cast<T>(value, key) : Fault.Of(RhinoReason.Unreadable, (key, text));

    private static KeyValuePair<Type, object> Typed<T>(
        SettingRead<T> read, Action<PersistentSettings, string, T> write, Action<PersistentSettings, string, T>? setDefault = null, SettingRead<T>? getDefault = null,
        Func<string, Option<T>>? parseDefault = null) where T : notnull
        => KeyValuePair.Create<Type, object>(typeof(T), new SettingAccess<T>(
            (node, key) => read(node, key, out T? value) && value is not null ? Some(value) : Option<T>.None,
            (node, key) => getDefault is not null && getDefault(node, key, out T? value) && value is not null ? Some(value)
                : parseDefault is not null && node.TryGetDefault(key, out string text) ? parseDefault(text) : Option<T>.None,
            write,
            setDefault,
            static (node, key, check) => node.RegisterSettingsValidator<T>(key, (_, args) => args.Cancel = !check(args.NewValue))));
}
