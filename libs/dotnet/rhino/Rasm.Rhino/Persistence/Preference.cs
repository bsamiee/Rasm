using System.Text.Json;
using LanguageExt.ClassInstances;
using Rasm.Rhino.Viewport;
using Rhino;
using Rhino.DocObjects;
using Rhino.PlugIns;

namespace Rasm.Rhino.Persistence;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ApplicationSetting<T>(string Section, string Key) where T : notnull {

    private SettingsNode Node => SettingsNode.Options.Child(Section);

    public IO<Option<T>> Read =>
        from supported in IO.lift(SettingOverloads<T>.Supported)
        let node = Node
        from source in node.Existing
        select source.Bind(settings => SettingOverloads<T>.Read(settings, Key) || SettingOverloads<T>.Default(settings, Key));

    public IO<Unit> Write(T value) => Preference.WriteSettings([Change(value)]);

    public ApplicationSettingChange Change(T value) =>
        new((Section, Key),
            from supported in IO.lift(SettingOverloads<T>.Supported)
            let node = Node
            from source in node.Created
            from writable in IO.lift(Fault.Unless(!(source.TryGetSettingIsReadOnly(Key, out bool locked) && locked), RhinoReason.Unwritable, Key))
            select Conversions.Present(SettingOverloads<T>.Read(source, Key).ForAll(held => !Conversions.Same(held, value)),
                IO.lift(() => SettingOverloads<T>.Write(source, Key, value))));
}

public sealed class ApplicationSettingChange {
    internal ApplicationSettingChange((string Section, string Key) address, IO<Option<IO<Unit>>> prepare) => (Address, Prepare) = (address, prepare);

    internal (string Section, string Key) Address { get; }

    internal IO<Option<IO<Unit>>> Prepare { get; }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Preference<T> {

    // --- [STATE]

    private readonly Func<T, IO<Unit>> _write;
    private readonly Option<HostEvent<Unit>> _signal;

    internal Preference(IO<T> read, Func<T, IO<Unit>> write, Option<HostEvent<Unit>> signal) => (Read, _write, _signal) = (read, write, signal);

    private event EventHandler? Written;

    public IO<T> Read { get; }

    internal HostEvent<Unit> Signal =>
        _signal.IfNone(() => Subscriptions.Inline<EventHandler, EventArgs>(handler => Written += handler, handler => Written -= handler, static handler => handler.Invoke).Signal);

    public Preference<TOut> Map<TOut>(Func<T, TOut> to, Func<TOut, T> from) =>
        new(Read.Map(to), value => Write(from(value)), Some(Signal));

    // --- [WRITES]

    public IO<Unit> Write(T value) => Read.Bind(held => Replaced(held, value));

    public IO<IO<Unit>> Swap(T value) =>
        from prior in Read
        from written in Replaced(prior, value)
        select Write(prior);

    public IO<Unit> Changed(Func<T, IO<Unit>> react) => Signal.Attach(_ => Read.Bind(react));

    private IO<Unit> Replaced(T prior, T value) =>
        unless(Conversions.Same(prior, value), _write(value) >> when(_signal.IsNone, IO.lift(() => Written?.Invoke(this, EventArgs.Empty))).As()).As();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Preference {

    // --- [SIGNALS]

    public static readonly HostEvent<Unit> AppSettingsChanged =
        Subscriptions.On<EventHandler, EventArgs>(static h => RhinoApp.AppSettingsChanged += h, static h => RhinoApp.AppSettingsChanged -= h, static handler => handler.Invoke).Signal;

    // --- [HOSTS]

    public static Preference<T> Of<T>(IO<T> read, Func<T, IO<Unit>> write, Option<HostEvent<Unit>> changed = default) => new(read, write, changed);

    public static Preference<T> Property<T>(Func<T> read, Action<T> write, Option<HostEvent<Unit>> changed = default) =>
        new(IO.lift(read), value => IO.lift(() => write(value)), changed);

    public static Preference<T> State<TState, T>(Func<TState> current, Action<TState> update, Func<TState, T> read, Action<TState, T> write) where TState : class =>
        new(IO.lift(() => read(current())), value => IO.lift(() => {
            TState state = current();
            write(state, value);
            update(state);
        }), Some(AppSettingsChanged));

    // --- [SETTINGS]

    public static Preference<T> Setting<T>(SettingsNode node, string key, T fallback, Option<Func<T, bool>> rule = default, bool hidden = false) where T : notnull =>
        (Registered: Registered(node, key, fallback, rule, hidden), Holds: fun((T value) => rule.ForAll(check => check(value)))) switch {
            var (registered, holds) => new(
                from settings in registered
                from held in IO.lift(() => SettingOverloads<T>.Read(settings, key).Filter(holds).IfNone(fallback))
                select held,
                value =>
                    from valid in IO.lift(Fault.Unless(holds(value), RhinoReason.Invalid, (key, value)))
                    from settings in registered
                    from writable in IO.lift(Fault.Unless(!(settings.TryGetSettingIsReadOnly(key, out bool locked) && locked), RhinoReason.Unwritable, key))
                    from written in IO.lift(() => SettingOverloads<T>.Write(settings, key, value))
                    from flushed in when(node.OwnedByRhino, IO.lift(static () => PlugIn.FlushSettingsSavedQueue())).As()
                    select unit,
                Some(node.Saved)),
        };

    public static Preference<Option<string>> Setting(SettingsNode node, string key, bool hidden = false) =>
        Setting(node, key, Conversions.Unset(Option<string>.None), hidden: hidden).Map(static held => Conversions.Present(held), static held => Conversions.Unset(held));

    private static IO<PersistentSettings> Registered<T>(SettingsNode node, string key, T fallback, Option<Func<T, bool>> rule, bool hidden) where T : notnull =>
        from supported in IO.lift(SettingOverloads<T>.Supported)
        from settings in node.Created
        from registered in IO.lift(() => SettingOverloads<T>.Register(settings, key, fallback, rule))
        from concealed in when(hidden, IO.lift(() => settings.HideSettingFromUserInterface(key))).As()
        select settings;

    public static IO<Unit> WriteSettings(Seq<ApplicationSettingChange> changes) =>
        (from writes in Products.Each(toSeq(changes.Reverse().DistinctBy(static change => change.Address).Reverse()).Map(static change => change.Prepare))
         let pending = writes.Somes()
         from committed in when(!pending.IsEmpty, Products.Each(pending).Map(unit)
             .Finally(IO.lift(static () => PlugIn.FlushSettingsSavedQueue()))).As()
         select unit).OnUiThread();

    // --- [DOCUMENTS]

    public static Preference<T> Dictionary<T>(DictionaryOwner owner, string key, T fallback, Option<HostEvent<Unit>> changed = default) where T : notnull =>
        new(
            from source in owner.Read
            from held in IO.lift(ArchivableDictionaries.Find<T>(source, key))
            select held.IfNone(fallback),
            value => owner.Edit(target => ArchivableDictionaries.Set(target, key, value)),
            changed);

    public static Preference<T> Document<T>(RhinoDoc doc, DocumentKey key, T fallback) where T : notnull =>
        Encoded(
            new(
                UserStrings.Value(doc, key),
                text => UserStrings.Write(doc, key, text).Map(unit),
                Some(Subscriptions.On<RhinoDoc.UserStringChangedArgs>(static h => RhinoDoc.UserStringChanged += h, static h => RhinoDoc.UserStringChanged -= h)
                    .Documents(static args => args.Document).In(doc.RuntimeSerialNumber).Signal)),
            key.Text, fallback);

    public static Preference<T> Viewport<T>(RhinoDoc doc, ViewportTarget target, string key, T fallback) where T : notnull =>
        Encoded(
            Viewports.Member(
                doc, target,
                port => IO.lift(() => Conversions.Present(port.GetUserString(key))),
                (port, text) => UserStrings.Write(port, toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(Seq((key, text)))) >> IO.lift(() => { doc.Modified = true; })),
            key, fallback);

    public static Preference<T> Object<T>(RhinoObject owner, string key, T fallback) where T : notnull =>
        (Doc: owner.Document, owner.Id) switch {
            var (doc, id) => Encoded(
                new(
                    IO.lift(() => Conversions.Required(doc.Objects.FindId(id)).Map(found => Conversions.Present(found.Attributes.GetUserString(key)))),
                    text =>
                        (from found in IO.lift(() => Conversions.Required(doc.Objects.FindId(id)))
                         from staged in use(() => found.Attributes.Duplicate())
                         from strung in UserStrings.Write(UserStrings.Of(staged.GetUserStrings()), staged.SetUserString, toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(Seq((key, text))))
                         from modified in Products.Accepted(() => doc.Objects.ModifyAttributes(found, staged, quiet: true))
                         select unit).Bracket(),
                    Some(Subscriptions.On<RhinoModifyObjectAttributesEventArgs>(static h => RhinoDoc.ModifyObjectAttributes += h, static h => RhinoDoc.ModifyObjectAttributes -= h)
                        .Choose(args => Conversions.Present(args.RhinoObject.Id == id && args.Document.RuntimeSerialNumber == doc.RuntimeSerialNumber, unit)))),
                key, fallback),
        };

    private static Preference<T> Encoded<T>(Preference<Option<string>> text, string key, T fallback) where T : notnull =>
        new(
            text.Read.Bind(held => IO.lift(held.Match(
                Some: stored => ArchivableDictionaries.Decoded(key, () => JsonSerializer.Deserialize<T>(stored, ArchivableDictionaries.Options)),
                None: () => fallback))),
            value => text.Write(Some(JsonSerializer.Serialize(value, ArchivableDictionaries.Options))
                .Filter(stored => !string.Equals(stored, JsonSerializer.Serialize(fallback, ArchivableDictionaries.Options), StringComparison.Ordinal))),
            Some(text.Signal));

    // --- [LIFECYCLE]

    public static IO<IO<Unit>> Swap(params Seq<IO<IO<Unit>>> swaps) =>
        swaps.Fold(
                IO.pure(Seq<IO<Unit>>()),
                static (applied, swap) => applied.Bind(done => swap.Map(restore => restore.Cons(done))
                    .Catch(error => Products.Each(IO.fail<Unit>(error).Cons(done)).Map(_ => done))))
            .Map(static restores => Products.Each(restores).Map(unit));

    public static IO<Unit> Hold(params Seq<IO<IO<Unit>>> swaps) =>
        Swap(swaps).Bind(Products.Released).Scoped();
}
