using System.Collections.Generic;
using System.Drawing;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;
using LanguageExt.ClassInstances;
using Microsoft.Extensions.Configuration;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Editing;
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

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SettingAccess<T>(
    Type NativeType, Func<SettingValue, bool, Fin<Option<T>>> Read,
    Action<SettingValue, bool, T> Write, Action<PersistentSettings, string, Func<T, bool>> Guard) where T : notnull {
    internal SettingValue? Find(PersistentSettings settings, string name) => settings.TryGetSettingsValue(NativeType, name, legacyKeyList: null);

    internal Fin<Option<T>> ReadFrom(PersistentSettings settings, string name, bool rest = false)
        => Find(settings, name) is { } entry
            ? Read(entry, rest).Bind(found => rest || found.IsSome ? found : Read(entry, true))
            : Option<T>.None;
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
            PlugInNode plugIn => Optional(PlugIn.Find(plugIn.Id)),
            WindowPositionNode window => Optional(PlugIn.Find(window.Id)),
            CommandNode { Command: var command } => Optional(command.PlugIn),
            SkinNode => None,
        };
}

public sealed record SettingsNode(SettingsRoot Root, Seq<string> Path = default) {

    // --- [NODES]

    internal const char ScopeSeparator = '/';

    public static SettingsNode Application { get; } = new(new SettingsRoot.ApplicationNode());

    public static Fin<SettingsNode> Current => Session.Current.Bind(For);

    internal static Fin<SettingsNode> For(HostSession owner)
        => owner.PlugIn.Bind(_ => owner.Product).Map(static id => new SettingsNode(new SettingsRoot.PlugInNode(id)));

    public static SettingsNode Options => Application.Child(nameof(Options));

    public string Scope => string.Join(ScopeSeparator, Path);

    public SettingsNode Child(string key) => this with { Path = Path.Add(key) };

    public IO<Option<PersistentSettings>> Existing => IO.lift(() => Root.Settings.Map(root => Find(root, Path))).OnMainThread;

    public IO<PersistentSettings> Created => IO.lift(() => Root.Settings.Map(root => Create(root, Path))).OnMainThread;

    public IO<SettingsAddress> Address
        => IO.lift(() => Root.Settings.Map(settings => new SettingsAddress(settings, Root.Owner) { Root = Some(Root) })).OnMainThread;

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
        return Existing.Bind(found => IO.lift(() => found.Traverse(settings => access.ReadFrom(settings, name, rest: true)).As().Map(static value => value.Bind(identity)))).OnMainThread;
    }

    public IO<Seq<(string Key, Option<Type> Type)>> Keys
        => Existing.Map(static found => found.ToSeq()
            .Bind(static node => toSeq(node.Keys).Map(key => (Key: key, Type: node.TryGetSettingType(key, out Type type) ? Optional(type) : None)))
            .Strict()).OnMainThread;

    public IO<Seq<SettingsNode>> Children => Existing.Map(found => found.ToSeq().Bind(static node => toSeq(node.ChildKeys)).Map(Child).Strict()).OnMainThread;

    // --- [WRITES]

    internal IO<Unit> Write<T>(PersistentSettings settings, string name, SettingAccess<T> access, Option<T> value, PreferenceSource.Node source) where T : notnull {
        IO<Unit> stored = value.Match(
            Some: held => from entry in IO.lift(() => settings.GetValue(name, access.NativeType))
                          from put in IO.lift(() => access.Write(entry, false, held))
                          from read in IO.lift(() => access.Read(entry, false))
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
                deliver => IO.lift(() => Root.Owner.ToFin(Fault.Of(RhinoReason.Missing, Root))).Bind(plugIn => SettingsAddress.Saves(plugIn).Subscribe(deliver))),
        };
}

public sealed record SettingsAddress(PersistentSettings Settings, Option<PlugIn> Owner = default) : StoreAddress {
    internal Option<SettingsRoot> Root { get; init; }

    internal Option<HostEvent<Unit>> Changed
        => Root.Filter(static root => root is SettingsRoot.ApplicationNode or SettingsRoot.SkinNode).Map(static root => new SettingsNode(root).Saved)
            || Owner.Map(static owner => Saves(owner).Signal());

    internal static HostEvent<PersistentSettingsSavedEventArgs> Saves(PlugIn owner)
        => HostEvent.Of<PersistentSettingsSavedEventArgs>(handler => owner.SettingsSaved += handler, handler => owner.SettingsSaved -= handler);

    protected override IO<StoreInterpreter> Connect(IO<Instant> now) => IO.lift(StoreInterpreter () => new SettingsInterpreter(now, this));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class SettingsConfigurationProvider(SettingsNode node) : ConfigurationProvider {
    internal IO<Unit> Refresh
        => node.Existing.Bind(found => IO.lift(() => ignore(Data = new Dictionary<string, string?>(
            HashMap<EqStringOrdinalIgnoreCase, string, string?>().AddOrUpdateRange(found.ToSeq().Bind(static settings => Rows(settings, []))),
            StringComparer.OrdinalIgnoreCase)))).OnMainThread;

    private static Seq<(string Key, string? Value)> Rows(PersistentSettings settings, Seq<string> path)
        => toSeq(settings.Keys)
            .Choose(key => settings.TryGetString(key, out string value) ? Some((Key: ConfigurationPath.Combine(path.Add(key)), Value: (string?)value)) : None)
            + toSeq(settings.ChildKeys).Choose(key => Conversions.Present(settings.TryGetChild(key, out PersistentSettings child), (Key: key, Child: child)))
                .Bind(row => Rows(row.Child, path.Add(row.Key)));
}

internal sealed class SettingsInterpreter(IO<Instant> now, SettingsAddress address) : StoreInterpreter(now) {
    private static readonly UTF8Encoding s_utf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    // --- [LIFECYCLE]

    protected override StoreCapabilities Capabilities
        => StoreCapabilities.Values | (address.Changed.IsSome ? StoreCapabilities.Watch | StoreCapabilities.ReadyWatch : StoreCapabilities.None);

    // --- [VALUES]

    protected override Fin<Execution<Option<(EncodedBytes Value, Revision Revision)>>> GetValue(string keyspace, string key)
        => Execution.Direct(IO.lift(() => SettingsNode.Find(address.Settings, Segments(keyspace))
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
            .Map(_ => Execution.Direct(IO.lift(() => SettingsNode.Find(address.Settings, Segments(keyspace)).Filter(node => node.TryGetSettingType(key, out Type _)))
                .Bind(found => found.Traverse(node =>
                    from writable in Writable(node, keyspace, key)
                    from deleted in IO.lift(() => node.DeleteItem(key))
                    from absent in IO.lift(() => Fault.Unless(!node.TryGetSettingType(key, out Type _), StorageReason.AccessDenied, (address, keyspace, key)))
                    from saved in Notify
                    select unit).As())
                .Map(static removed => removed.IsSome).OnMainThread));

    protected override Fin<Execution<Seq<string>>> ScanValues(string keyspace, Page page)
        => Execution.Direct(IO.lift(() => SettingsNode.Find(address.Settings, Segments(keyspace))
            .Map(node => page.Over(node.Keys, identity)).IfNone(Seq<string>())).OnMainThread);

    private IO<Unit> Writable(PersistentSettings node, string keyspace, string key)
        => IO.lift(() => Fault.Unless(!SettingsNode.ReadOnly(node, key), StorageReason.AccessDenied, (address, keyspace, key)));

    private IO<Unit> Written(string keyspace, string key, string text)
        => from node in IO.lift(() => SettingsNode.Create(address.Settings, Segments(keyspace)))
           from writable in Writable(node, keyspace, key)
           from written in IO.lift(() => node.SetString(key, text))
           from landed in IO.lift(() => Fault.Unless(
               node.TryGetString(key, out string held) && string.Equals(held, text, StringComparison.Ordinal), StorageReason.Invalid, (address, keyspace, key)))
           from saved in Notify
           select landed;

    private IO<Unit> Notify => address.Root.Map(static root => new SettingsNode(root).Notify).IfNone(unitIO);

    private static Seq<string> Segments(string keyspace) => toSeq(keyspace.Split(SettingsNode.ScopeSeparator, StringSplitOptions.RemoveEmptyEntries));

    // --- [NOTICES]

    protected override Fin<Execution<WatchSubscription>> OpenWatch(string channel, Option<string> prefix)
        => address.Changed.Match<Fin<Execution<WatchSubscription>>>(
            Some: changed => Execution.Direct(WatchSubscription.FromEvents<Unit>(channel, prefix,
                deliver => changed.Observe(_ => deliver(None)),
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

    public static SettingAccess<T> Of<T>(Func<string, Fin<T>> decode) where T : notnull
        => s_types.GetValueOrDefault(typeof(T)) is SettingAccess<T> typed ? typed : Encoded(decode);

    private static SettingAccess<T> Encoded<T>(Func<string, Fin<T>> decode) where T : notnull {
        Fin<T> Read(string key, string text) => typeof(T).IsEnum
            ? Enum.TryParse(typeof(T), text, out object? value) ? Conversions.Cast<T>(value, key) : Fault.Of(RhinoReason.Unreadable, (key, text))
            : decode(text);
        return new(
            typeof(string),
            (entry, rest) => s_text.Read(entry, rest).Bind(found => found.Bind(Conversions.Present).Traverse(text => Read(entry.Name, text)).As()),
            (entry, rest, value) => s_text.Write(entry, rest,
                typeof(T).IsEnum ? Enum.Format(typeof(T), value, rest ? "D" : "G") : JsonSerializer.Serialize(value, DictionaryCodec.Options)),
            (node, key, check) => s_text.Guard(node, key, text => Read(key, text).Exists(check)));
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
