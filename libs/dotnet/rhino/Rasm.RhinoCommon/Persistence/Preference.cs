using System.Runtime.CompilerServices;
using System.Text.Json;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.DocObjects;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Persistence;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Preference<T> {

    // --- [STATE]

    private readonly Func<T, IO<Unit>> _write;
    private readonly Option<HostEvent<Unit>> _signal;

    internal Preference(IO<T> read, Func<T, IO<Unit>> write, Option<HostEvent<Unit>> signal) => (Read, _write, _signal) = (read, write, signal);

    private event EventHandler? Written;

    public IO<T> Read { get; }

    internal HostEvent<Unit> Signal
        => _signal.IfNone(() => Subscriptions.On<EventHandler, EventArgs>(handler => Written += handler, handler => Written -= handler, static handler => handler.Invoke).Signal);

    public Preference<TOut> Map<TOut>(Func<T, TOut> to, Func<TOut, T> from)
        => new(Read.Map(to), value => Write(from(value)), Some(Signal));

    // --- [WRITES]

    public IO<Unit> Write(T value) => Read.Bind(held => Replaced(held, value));

    public IO<IO<Unit>> Swap(T value)
        => from prior in Read
           from written in Replaced(prior, value)
           select Write(prior);

    public IO<Unit> Changed(Func<T, IO<Unit>> react) => Signal.Attach(_ => Read.Bind(react));

    private IO<Unit> Replaced(T prior, T value)
        => unless(Conversions.Same(prior, value), _write(value) >> when(_signal.IsNone, IO.lift(() => Written?.Invoke(this, EventArgs.Empty))).As()).As();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Preference {

    // --- [SIGNALS]

    public static readonly HostEvent<Unit> AppSettingsChanged =
        Subscriptions.On<EventHandler, EventArgs>(static h => RhinoApp.AppSettingsChanged += h, static h => RhinoApp.AppSettingsChanged -= h, static handler => handler.Invoke).Signal;

    // --- [HOSTS]

    public static Preference<T> Of<T>(IO<T> read, Func<T, IO<Unit>> write, Option<HostEvent<Unit>> changed = default) => new(read, write, changed);

    public static Preference<T> Property<T>(Func<T> read, Action<T> write, Option<HostEvent<Unit>> changed = default)
        => new(IO.lift(read), value => IO.lift(() => write(value)), changed);

    public static Preference<T> State<TState, T>(Func<TState> current, Action<TState> update, Func<TState, T> read, Action<TState, T> write) where TState : class
        => new(IO.lift(() => read(current())), value => IO.lift(() => {
            TState state = current();
            write(state, value);
            update(state);
        }), Some(AppSettingsChanged));

    // --- [SETTINGS]

    public static Preference<T> Setting<T>(SettingsNode node, string key, T fallback, Option<Func<T, bool>> rule = default, bool hidden = false) where T : notnull
        => Registered(node, key, SettingAccess.Of<T>(), fallback, rule, hidden);

    public static Preference<T> Choice<T>(SettingsNode node, string key, T fallback, Option<Func<T, bool>> rule = default, bool hidden = false) where T : struct, Enum
        => Registered(node, key, SettingAccess.Choice<T>(), fallback, rule, hidden);

    public static Preference<Option<T>> Stored<T>(SettingsNode node, string key, bool hidden = false) where T : notnull
        => new(
            from access in IO.lift(SettingAccess.Of<T>)
            from found in node.Existing
            from held in IO.lift(() => found.Bind(settings => access.Read(settings, key) || access.Default(settings, key)))
            select held,
            value =>
                from access in IO.lift(SettingAccess.Of<T>)
                from settings in node.Created
                from written in Written(node, settings, key, () => value.Match(
                    Some: held => {
                        access.Set(settings, key, held);
                        Conversions.Present(hidden, key).Iter(settings.HideSettingFromUserInterface);
                    },
                    None: () => settings.DeleteItem(key)))
                select written,
            Some(node.Saved));

    private static Preference<T> Registered<T>(SettingsNode node, string key, Fin<SettingAccess<T>> found, T fallback, Option<Func<T, bool>> rule, bool hidden) where T : notnull {
        bool Holds(T value) => rule.ForAll(check => check(value));
        ConditionalWeakTable<PersistentSettings, PersistentSettings> registered = [];
        IO<(SettingAccess<T> Access, PersistentSettings Settings)> opened =
            from access in IO.lift(found)
            from settings in node.Created
            from known in IO.lift(() => registered.GetOrAdd(settings, held => access.Register(held, key, fallback, rule, hidden)))
            select (access, known);
        return new(
            opened.Map(at => at.Access.Read(at.Settings, key).Filter(Holds).IfNone(fallback)),
            value =>
                from valid in IO.lift(() => Fault.Unless(Holds(value), RhinoReason.Invalid, (key, value)))
                from at in opened
                from written in Written(node, at.Settings, key, () => at.Access.Set(at.Settings, key, value))
                select written,
            Some(node.Saved));
    }

    private static IO<Unit> Written(SettingsNode node, PersistentSettings settings, string key, Action write)
        => from writable in IO.lift(() => Fault.Unless(!(settings.TryGetSettingIsReadOnly(key, out bool locked) && locked), RhinoReason.Unwritable, key))
           from written in IO.lift(write)
           from flushed in when(node.OwnedByRhino, IO.lift(static () => PlugIn.FlushSettingsSavedQueue()).OnUiThread()).As()
           select unit;

    // --- [DOCUMENTS]

    public static Preference<T> Dictionary<T>(DictionaryOwner owner, string key, T fallback, Option<HostEvent<Unit>> changed = default) where T : notnull
        => new(
            owner.Read.Bind(source => IO.lift(() => ArchivableDictionaries.Find<T>(source, key).Map(held => held.IfNone(fallback)))),
            value => owner.Edit(target => ArchivableDictionaries.Set(target, key, value)),
            changed);

    public static Preference<T> Document<T>(RhinoDoc doc, DocumentKey key, T fallback) where T : notnull
        => Encoded(
            new(
                UserStrings.Value(doc, key),
                text => UserStrings.Write(doc, key, text).Map(unit),
                Some(Subscriptions.On<RhinoDoc.UserStringChangedArgs>(static h => RhinoDoc.UserStringChanged += h, static h => RhinoDoc.UserStringChanged -= h)
                    .Documents(static args => args.Document).In(doc.RuntimeSerialNumber).Signal)),
            key.Text, fallback);

    public static Preference<T> Viewport<T>(RhinoDoc doc, ViewportTarget target, string key, T fallback) where T : notnull
        => Encoded(
            Viewports.Member(
                doc, target,
                port => IO.lift(() => Conversions.Present(port.GetUserString(key))),
                (port, text) => Products.Accepted(() => port.SetUserString(key, Conversions.Unset(text))) >> IO.lift(() => { doc.Modified = true; })),
            key, fallback);

    public static Preference<T> Object<T>(RhinoDoc doc, Guid id, string key, T fallback) where T : notnull
        => Encoded(
            new(
                IO.lift(() => Conversions.Required(doc.Objects.FindId(id)).Map(found => Conversions.Present(found.Attributes.GetUserString(key)))),
                text =>
                    (from found in IO.lift(() => Conversions.Required(doc.Objects.FindId(id)))
                     from staged in use(() => found.Attributes.Duplicate())
                     from strung in Products.Accepted(() => staged.SetUserString(key, Conversions.Unset(text)))
                     from modified in Products.Accepted(() => doc.Objects.ModifyAttributes(found, staged, quiet: true))
                     select unit).Bracket(),
                Some(Subscriptions.On<RhinoModifyObjectAttributesEventArgs>(static h => RhinoDoc.ModifyObjectAttributes += h, static h => RhinoDoc.ModifyObjectAttributes -= h)
                    .Choose(args => Conversions.Present(args.RhinoObject.Id == id && args.Document.RuntimeSerialNumber == doc.RuntimeSerialNumber, unit)))),
            key, fallback);

    private static Preference<T> Encoded<T>(Preference<Option<string>> text, string key, T fallback) where T : notnull
        => new(
            text.Read.Bind(held => IO.lift(held.Match(
                Some: stored => ArchivableDictionaries.Decoded(key, () => JsonSerializer.Deserialize<T>(stored, ArchivableDictionaries.Options)),
                None: () => fallback))),
            value => text.Write(Conversions.Same(value, fallback) ? None : Some(JsonSerializer.Serialize(value, ArchivableDictionaries.Options))),
            Some(text.Signal));

    // --- [LIFECYCLE]

    public static IO<IO<Unit>> Swap(params Seq<IO<IO<Unit>>> swaps)
        => swaps.Fold(
                IO.pure(Seq<IO<Unit>>()),
                static (applied, swap) => applied.Bind(done => swap.Map(restore => restore.Cons(done))
                    .Catch(error => Products.Each(IO.fail<Unit>(error).Cons(done)).Map(_ => done))))
            .Map(static restores => Products.Each(restores).Map(unit));

    public static IO<Unit> Hold(params Seq<IO<IO<Unit>>> swaps)
        => Swap(swaps).Bind(Products.Released).Scoped();
}
