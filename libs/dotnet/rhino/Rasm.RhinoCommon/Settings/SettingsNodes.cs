using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text;
using Microsoft.Extensions.Configuration;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Documents;
using Rasm.RhinoCommon.Documents;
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
    Func<PersistentSettings, string, Option<T>> Get,
    Option<Func<PersistentSettings, string, Option<T>>> GetDefault,
    Action<PersistentSettings, string, T> Set,
    Option<Action<PersistentSettings, string, T>> SetDefault,
    Action<PersistentSettings, string, Func<T, bool>> Guard) where T : notnull {
    public Option<T> Default(PersistentSettings settings, string key) => GetDefault.Bind(read => read(settings, key));

    public IO<Unit> Registered(PersistentSettings settings, string key, T fallback, Option<Func<T, bool>> rule, bool hidden)
        => from validated in IO.lift(() => rule.Iter(check => Guard(settings, key, check)))
           from defaulted in IO.lift(() => SetDefault.Iter(set => set(settings, key, fallback)))
           from concealed in when(hidden && settings.TryGetSettingType(key, out Type _), IO.lift(() => settings.HideSettingFromUserInterface(key))).As()
           select unit;
}

public closed record SettingsRoot {
    public sealed record ApplicationNode : SettingsRoot;

    public sealed record PlugInNode(Guid Id) : SettingsRoot;

    public sealed record CommandNode(Command Command) : SettingsRoot;

    public sealed record WindowPositionNode(Guid Id) : SettingsRoot;

    public sealed record SkinNode(Skin Skin) : SettingsRoot;

    internal Fin<PersistentSettings> Settings
        => this switch {
            ApplicationNode => PersistentSettings.FromPlugInId(RhinoApp.CurrentRhinoId),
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

    public static Fin<SettingsNode> Current => Session.PlugIn.Map(static plugIn => new SettingsNode(new SettingsRoot.PlugInNode(plugIn.Id)));

    public static SettingsNode Options => Application.Child(nameof(Options));

    public string Scope => string.Join(ScopeSeparator, Path);

    internal bool OwnedByRhino => Root is SettingsRoot.ApplicationNode;

    public SettingsNode Child(string key) => this with { Path = Path.Add(key) };

    public IO<Option<PersistentSettings>> Existing
        => IO.lift(() => Root.Settings.Map(root => Path.Fold(Some(root), static (held, key) =>
            held.Bind(parent => Conversions.Present(parent.TryGetChild(key, out PersistentSettings child), child)))));

    public IO<PersistentSettings> Created => IO.lift(() => Root.Settings.Map(root => Path.Fold(root, static (parent, key) => parent.AddChild(key))));

    public IO<SettingsAddress> Address => IO.lift(() => Root.Settings.Map(settings => new SettingsAddress(settings, Root.Owner)));

    public IO<Unit> Delete(string key)
        => Existing.Bind(found => found.Filter(node => node.ChildKeys.Contains(key)).Traverse(node => IO.lift(() => node.DeleteChild(key))).As()).Map(static _ => unit);

    // --- [READS]

    public IO<Option<T>> Default<T>(Key key) where T : notnull
        => Existing.Map(found => found.Bind(settings => SettingAccess.Of(text => Preference.Decoded<T>(key, None, text)).Default(settings, key.Identifier)));

    public IO<Seq<(string Key, Option<Type> Type)>> Keys
        => Existing.Map(static found => found.ToSeq()
            .Bind(static node => toSeq(node.Keys).Map(key => (Key: key, Type: Conversions.Present(node.TryGetSettingType(key, out Type type), type))))
            .Strict());

    public IO<Seq<SettingsNode>> Children => Existing.Map(found => found.ToSeq().Bind(static node => toSeq(node.ChildKeys)).Map(Child).Strict());

    // --- [WRITES]

    internal IO<Unit> Written<T>(PersistentSettings settings, Key key, SettingAccess<T> access, Option<T> value, bool hidden) where T : notnull
        => from writable in IO.lift(() => Fault.Unless(!(settings.TryGetSettingIsReadOnly(key.Identifier, out bool locked) && locked), RhinoReason.Unwritable, key))
           from written in value.Match(
               Some: held => IO.lift(() => access.Set(settings, key.Identifier, held))
                   >> when(hidden, IO.lift(() => settings.HideSettingFromUserInterface(key.Identifier))).As(),
               None: () => IO.lift(() => settings.DeleteItem(key.Identifier)))
           from landed in IO.lift(() => Fault.Unless(
               value.ForAll(held => access.Get(settings, key.Identifier).Exists(read => Conversions.Same(read, held))), RhinoReason.Invalid, key))
           from flushed in when(OwnedByRhino, IO.lift(static () => PlugIn.FlushSettingsSavedQueue()).OnMainThread).As()
           from bumped in when(Root is SettingsRoot.SkinNode, s_skinWrites.SwapIO(static count => unchecked(count + 1)).Map(static _ => unit)).As()
           select unit;

    // --- [EVENTS]

    private static readonly Atom<uint> s_skinWrites = Atom(0u);

    private static readonly HostEvent<SettingsSave> s_rhinoSaves =
        HostEvent.Of<PersistentSettingsSavedEventArgs>(static handler => add_SettingsSaved(owner: null, handler), static handler => remove_SettingsSaved(owner: null, handler))
            .Choose(static args => Some(new SettingsSave(RhinoApp.CurrentRhinoId, args.SavedByThisRhino)));

    public HostEvent<Unit> Saved
        => Root switch {
            SettingsRoot.SkinNode => HostEvent.Of(s_skinWrites).Signal,
            SettingsRoot.ApplicationNode or SettingsRoot.PlugInNode or SettingsRoot.CommandNode or SettingsRoot.WindowPositionNode => Saves.Signal,
        };

    public HostEvent<SettingsSave> SavedByAnotherRhino => Saves.Choose(static save => Conversions.Present(!save.ByThisRhino, save));

    private HostEvent<SettingsSave> Saves
        => (Root, OwnedByRhino) switch {
            (_, true) => s_rhinoSaves,
            (SettingsRoot.SkinNode, false) => HostEvent.Empty<SettingsSave>(),
            (SettingsRoot.ApplicationNode or SettingsRoot.PlugInNode or SettingsRoot.CommandNode or SettingsRoot.WindowPositionNode, false) => new(
                $"{Root}.{nameof(PlugIn.SettingsSaved)}",
                deliver => IO.lift(() => Root.Owner).Bind(found => found.Match(
                    Some: plugIn => HostEvent.Of<PersistentSettingsSavedEventArgs>(handler => plugIn.SettingsSaved += handler, handler => plugIn.SettingsSaved -= handler)
                        .Choose(args => Some(new SettingsSave(plugIn.Id, args.SavedByThisRhino)))
                        .Subscribe(deliver),
                    None: static () => unitIO))),
        };

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void add_SettingsSaved([UnsafeAccessorType("Rhino.RhinoApp, RhinoCommon")] object? owner, EventHandler<PersistentSettingsSavedEventArgs> value);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void remove_SettingsSaved([UnsafeAccessorType("Rhino.RhinoApp, RhinoCommon")] object? owner, EventHandler<PersistentSettingsSavedEventArgs> value);
}

public sealed record SettingsSave(Guid PlugIn, bool ByThisRhino);

public sealed record SettingsAddress(PersistentSettings Settings, Option<PlugIn> Owner = default) : StoreAddress {
    protected override IO<StoreInterpreter> Connect(IO<Instant> now) => IO.lift(StoreInterpreter () => new SettingsInterpreter(now, this));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class SettingsConfigurationProvider(SettingsNode node) : ConfigurationProvider {
    public override void Load()
        => Data = new Dictionary<string, string?>(Session.Run(node.Existing.Map(static found => found.Map(static settings => Rows(settings, [])).IfNone([]))).ThrowIfFail(), StringComparer.OrdinalIgnoreCase);

    private static Seq<KeyValuePair<string, string?>> Rows(PersistentSettings settings, Seq<string> path)
        => toSeq(settings.Keys).Choose(key => settings.TryGetString(key, out string value) ? Some(KeyValuePair.Create(ConfigurationPath.Combine(path.Add(key)), (string?)value)) : None)
            + toSeq(settings.ChildKeys).Choose(key => Conversions.Present(settings.TryGetChild(key, out PersistentSettings child), (Key: key, Child: child)))
                .Bind(row => Rows(row.Child, path.Add(row.Key)));
}

internal sealed class SettingsInterpreter(IO<Instant> now, SettingsAddress address) : StoreInterpreter(now) {

    // --- [VALUES]

    protected override Fin<IO<IO<Option<(EncodedBytes Value, Revision Revision)>>>> GetValue(string keyspace, string key)
        => IO.lift(() => Found(keyspace)
                .Bind(node => node.TryGetString(key, out string text) ? Some(Encoding.UTF8.GetBytes(text)) : None)
                .Map(static bytes => (Value: new EncodedBytes(CodecKind.Json, bytes), Revision: Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, bytes)))))
            .OnMainThread
            .Map(static found => IO.pure(found));

    protected override Fin<IO<IO<Revision>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => (when, expiry, value.Kind == CodecKind.Json) switch {
            ( { IsSome: true }, _, _) or (_, { IsSome: true }, _) or (_, _, false)
                => Fault.Of(DataReason.Unsupported, (address, Keyspace: keyspace, Key: key, When: when, Expiry: expiry, Content: value.Kind)),
            (_, _, true) => Written(keyspace, key, Encoding.UTF8.GetString(value.Bytes.Span)).OnMainThread.Map(_ => IO.pure(Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, value.Bytes.Span)))),
        };

    protected override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => when.Match<Fin<IO<IO<bool>>>>(
            Some: held => Fault.Of(DataReason.Unsupported, (address, Keyspace: keyspace, Key: key, Precondition: held)),
            None: () => IO.lift(() => Found(keyspace).Filter(node => node.Keys.Contains(key)))
                .Bind(found => found.Traverse(node => IO.lift(() => node.DeleteItem(key))).As())
                .OnMainThread
                .Map(static removed => IO.pure(removed.IsSome)));

    protected override Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Page page)
        => IO.lift(() => Found(keyspace).Map(node => page.Over(node.Keys, identity)).IfNone(Seq<string>()))
            .OnMainThread
            .Map(static keys => IO.pure(keys));

    private IO<Unit> Written(string keyspace, string key, string text)
        => from node in IO.lift(() => Made(keyspace))
           from writable in IO.lift(() => Fault.Unless(!(node.TryGetSettingIsReadOnly(key, out bool locked) && locked), DataReason.AccessDenied, (address, Keyspace: keyspace, Key: key)))
           from written in IO.lift(() => node.SetString(key, text))
           from landed in IO.lift(() => Fault.Unless(
               node.TryGetString(key, out string held) && string.Equals(held, text, StringComparison.Ordinal), DataReason.Invalid, (address, Keyspace: keyspace, Key: key)))
           select landed;

    // --- [NOTICES]

    protected override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => address.Owner.Match<Fin<IO<IO<Source<ChangeNotice>>>>>(
            Some: plugIn => IO.pure(IO.pure(
                HostEvent.Of<PersistentSettingsSavedEventArgs>(handler => plugIn.SettingsSaved += handler, handler => plugIn.SettingsSaved -= handler).Feed
                    .Bind(_ => MonadIO.liftIO<Source, Instant>(Now).Map(at => new ChangeNotice(channel, "", ChangeKind.Invalidated, None, at))))),
            None: () => Fault.Of(DataReason.Unsupported, (address, Channel: channel)));

    // --- [NODES]

    private Option<PersistentSettings> Found(string keyspace)
        => Segments(keyspace).Fold(Some(address.Settings), static (held, key) => held.Bind(parent => Conversions.Present(parent.TryGetChild(key, out PersistentSettings child), child)));

    private PersistentSettings Made(string keyspace) => Segments(keyspace).Fold(address.Settings, static (parent, key) => parent.AddChild(key));

    private static Seq<string> Segments(string keyspace) => toSeq(keyspace.Split(SettingsNode.ScopeSeparator, StringSplitOptions.RemoveEmptyEntries));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SettingAccess {
    private static readonly FrozenDictionary<Type, object> s_types = new KeyValuePair<Type, object>[] {
        Typed(
            static (settings, key, out value) => settings.TryGetBool(key, out value),
            Some<SettingRead<bool>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetBool(key, value),
            Some<Action<PersistentSettings, string, bool>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed(
            static (settings, key, out value) => settings.TryGetByte(key, out value),
            Some<SettingRead<byte>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetByte(key, value),
            Some<Action<PersistentSettings, string, byte>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed(
            static (settings, key, out value) => settings.TryGetChar(key, out value),
            Some<SettingRead<char>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetChar(key, value),
            Some<Action<PersistentSettings, string, char>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed(
            static (settings, key, out value) => settings.TryGetInteger(key, out value),
            Some<SettingRead<int>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetInteger(key, value),
            Some<Action<PersistentSettings, string, int>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed<uint>(
            static (settings, key, out value) => settings.TryGetUnsignedInteger(key, out value),
            None,
            static (settings, key, value) => settings.SetUnsignedInteger(key, value),
            None),
        Typed(
            static (settings, key, out value) => settings.TryGetDouble(key, out value),
            Some<SettingRead<double>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetDouble(key, value),
            Some<Action<PersistentSettings, string, double>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed(
            static (settings, key, out value) => settings.TryGetString(key, out value),
            Some<SettingRead<string>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetString(key, value),
            Some<Action<PersistentSettings, string, string>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed(
            static (settings, key, out value) => settings.TryGetStringList(key, out value),
            Some<SettingRead<string[]>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetStringList(key, value),
            Some<Action<PersistentSettings, string, string[]>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed(
            static (settings, key, out value) => settings.TryGetStringDictionary(key, out value),
            None,
            static (settings, key, value) => settings.SetStringDictionary(key, value),
            Some<Action<PersistentSettings, string, KeyValuePair<string, string>[]>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed(
            static (settings, key, out value) => settings.TryGetGuid(key, out value),
            None,
            static (settings, key, value) => settings.SetGuid(key, value),
            Some<Action<PersistentSettings, string, Guid>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed(
            static (settings, key, out value) => settings.TryGetDate(key, out value),
            Some<SettingRead<DateTime>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetDate(key, value),
            Some<Action<PersistentSettings, string, DateTime>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed(
            static (settings, key, out value) => settings.TryGetColor(key, out value),
            Some<SettingRead<Color>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetColor(key, value),
            Some<Action<PersistentSettings, string, Color>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed(
            static (settings, key, out value) => settings.TryGetPoint(key, out value),
            None,
            static (settings, key, value) => settings.SetPoint(key, value),
            Some<Action<PersistentSettings, string, System.Drawing.Point>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed(
            static (settings, key, out value) => settings.TryGetPoint3d(key, out value),
            Some<SettingRead<Point3d>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetPoint3d(key, value),
            Some<Action<PersistentSettings, string, Point3d>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed(
            static (settings, key, out value) => settings.TryGetSize(key, out value),
            Some<SettingRead<Size>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetSize(key, value),
            Some<Action<PersistentSettings, string, Size>>(static (settings, key, value) => settings.SetDefault(key, value))),
        Typed(
            static (settings, key, out value) => settings.TryGetRectangle(key, out value),
            Some<SettingRead<Rectangle>>(static (settings, key, out value) => settings.TryGetDefault(key, out value)),
            static (settings, key, value) => settings.SetRectangle(key, value),
            Some<Action<PersistentSettings, string, Rectangle>>(static (settings, key, value) => settings.SetDefault(key, value))),
    }.ToFrozenDictionary();

    public static SettingAccess<T> Of<T>(Func<string, Fin<T>> decode) where T : notnull
        => (s_types.GetValueOrDefault(typeof(T)), typeof(T).IsEnum) switch {
            (SettingAccess<T> typed, _) => typed,
            (_, true) => new(
                static (settings, key) => Conversions.Present(settings.TryGetInteger(key, out int stored), stored).Map(Chosen<T>),
                Some<Func<PersistentSettings, string, Option<T>>>(static (settings, key) => Conversions.Present(settings.TryGetDefault(key, out int stored), stored).Map(Chosen<T>)),
                static (settings, key, value) => settings.SetInteger(key, Convert.ToInt32(value, CultureInfo.InvariantCulture)),
                Some<Action<PersistentSettings, string, T>>(static (settings, key, value) => settings.SetDefault(key, Convert.ToInt32(value, CultureInfo.InvariantCulture))),
                static (settings, key, check) => settings.RegisterSettingsValidator<int>(key, (_, args) => args.Cancel = !check(Chosen<T>(args.NewValue)))),
            _ => new(
                Text(static (settings, key, out value) => settings.TryGetString(key, out value), decode),
                Some(Text(static (settings, key, out value) => settings.TryGetDefault(key, out value), decode)),
                static (settings, key, value) => settings.SetString(key, Preference.Serialized(value)),
                Some<Action<PersistentSettings, string, T>>(static (settings, key, value) => settings.SetDefault(key, Preference.Serialized(value))),
                (settings, key, check) => settings.RegisterSettingsValidator<string>(key, (_, args) => args.Cancel = !decode(args.NewValue).Exists(check))),
        };

    private static T Chosen<T>(int stored) where T : notnull => (T)Enum.ToObject(typeof(T), stored);

    private static KeyValuePair<Type, object> Typed<T>(
        SettingRead<T> get, Option<SettingRead<T>> getDefault, Action<PersistentSettings, string, T> set, Option<Action<PersistentSettings, string, T>> setDefault) where T : notnull
        => KeyValuePair.Create<Type, object>(typeof(T), new SettingAccess<T>(
            Held(get),
            getDefault.Map(static read => Held(read)),
            set,
            setDefault,
            static (settings, key, check) => settings.RegisterSettingsValidator<T>(key, (_, args) => args.Cancel = !check(args.NewValue))));

    private static Func<PersistentSettings, string, Option<T>> Held<T>(SettingRead<T> read)
        => (settings, key) => read(settings, key, out T? value) && value is not (null or string { Length: 0 }) ? Some(value) : None;

    private static Func<PersistentSettings, string, Option<T>> Text<T>(SettingRead<string> read, Func<string, Fin<T>> decode) where T : notnull
        => (settings, key) => Held(read)(settings, key).Bind(text => decode(text).ToOption());
}
