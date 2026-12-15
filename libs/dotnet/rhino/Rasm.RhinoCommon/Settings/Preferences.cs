using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.UI.Editing;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public closed record PreferenceSource {
    public sealed record Node(SettingsNode Settings, bool Hidden = false) : PreferenceSource;

    public sealed record Document(RhinoDoc Doc, KeyName Section) : PreferenceSource;

    public sealed record Viewport(RhinoDoc Doc, ViewportTarget Target) : PreferenceSource;

    public sealed record Object(RhinoDoc Doc, Guid Id) : PreferenceSource;

    public sealed record Dictionary(DictionaryOwner Owner, Option<HostEvent<Unit>> Changed = default) : PreferenceSource;

    public static implicit operator PreferenceSource(SettingsNode settings) => new Node(settings);

    internal Preference<Option<string>> Text(Key key)
        => this switch {
            Node => Preference.Stored<string>(this, key),
            Document { Doc: var doc, Section: var section } => new(
                UserText.Read(doc, Some(section)).Map(held => held.Find(key.Identifier)),
                text => UserText.Write(doc, Edits(key, text), Some(section)),
                Some(DocumentEvents.UserTextChanged.In(doc).Signal)),
            Viewport { Doc: var doc, Target: var target } => Viewports.Member(
                doc,
                target,
                port => UserText.Read(port).Map(held => held.Find(key.Identifier)),
                (port, text) => UserText.Write(port, Edits(key, text)) >> IO.lift(() => doc.Modified = true).Map(static _ => unit)),
            Object { Doc: var doc, Id: var id } => new(
                Found(doc, id).Bind(static found => UserText.Read(found)).Map(held => held.Find(key.Identifier)),
                text => Found(doc, id).Bind(found => UserText.Write(found, Edits(key, text))),
                Some(DocumentEvents.AttributesChanged.In(doc).Choose(args => Conversions.Present(args.RhinoObject.Id == id, unit)))),
            Dictionary { Owner: var owner, Changed: var changed } => new(
                owner.Read.Bind(dictionary => IO.lift(dictionary.Find<string>(key.Identifier))),
                text => owner.Edit(dictionary => text.Match(
                    Some: held => dictionary.Put(key.Identifier, held),
                    None: () => Fin.Succ(ignore(dictionary.Remove(key.Identifier))))),
                changed),
        };

    private static IO<RhinoObject> Found(RhinoDoc doc, Guid id) => IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id));

    private static HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> Edits(Key key, Option<string> text)
        => HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((key.Identifier, text));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Preference<T> where T : notnull {

    // --- [STATE]

    private readonly Func<T, IO<Unit>> _write;
    private readonly Option<HostEvent<Unit>> _changed;
    private readonly Atom<uint> _writes = Atom(0u);
    private readonly Atom<Seq<(object Holder, T Value)>> _layers = Atom(Seq<(object Holder, T Value)>());

    internal Preference(IO<T> read, Func<T, IO<Unit>> write, Option<HostEvent<Unit>> changed) => (Read, _write, _changed) = (read, write, changed);

    public IO<T> Read { get; }

    public StateSource<T> State => new(Read.Map(static value => Seq(value)), Signal.Source, commit => Read.Bind(held => IO.lift(commit.Change(held))).Bind(Write));

    internal HostEvent<Unit> Signal => _changed.IfNone(() => HostEvent.Of(_writes).Signal);

    public Preference<TOut> Map<TOut>(Func<T, TOut> to, Func<TOut, T> from) where TOut : notnull => new(Read.Map(to), value => Write(from(value)), Some(Signal));

    // --- [WRITES]

    public IO<Unit> Write(T value) => Read.Bind(held => Replaced(held, value));

    public IO<IO<Unit>> Swap(T value)
        => from prior in Read
           from written in Replaced(prior, value)
           select Write(prior);

    public IO<Unit> Held(T value)
        => Products.Acquired(
                (from prior in Read
                 from written in Write(value)
                 let holder = new object()
                 from layered in _layers.SwapIO(layers => (layers switch {
                     { IsEmpty: true } => Seq<(object Holder, T Value)>((_layers, prior)),
                     _ => layers,
                 }).Add((holder, value)))
                 select holder).OnMainThread,
                holder => (from layers in _layers.ValueIO
                           let remaining = layers.Filter(layer => !ReferenceEquals(layer.Holder, holder)).Strict()
                           from kept in _layers.SwapIO(_ => remaining switch {
                               [_] => [],
                               _ => remaining,
                           })
                           from restored in remaining.Last.Map(top => Write(top.Value)).IfNone(unitIO)
                           select unit).OnMainThread)
            .Map(static _ => unit);

    public IO<Unit> Changed(Func<T, IO<Unit>> react) => Signal.Within(_ => Read.Bind(react));

    private IO<Unit> Replaced(T prior, T value)
        => unless(Conversions.Same(prior, value), _write(value) >> when(_changed.IsNone, _writes.SwapIO(static count => unchecked(count + 1)).Map(static _ => unit)).As()).As();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Preference {

    // --- [SOURCES]

    public static Preference<T> Of<T>(PreferenceSource source, Key key, T fallback, Option<Func<T, bool>> rule = default) where T : notnull
        => source switch {
            PreferenceSource.Node { Settings: var node, Hidden: var hidden } => Registered(
                node, key, hidden, fallback, rule, SettingAccess.Of<T>(text => Recalled(key, fallback, text)), new ConditionalWeakTable<PersistentSettings, PersistentSettings>()),
            PreferenceSource.Dictionary { Owner: var owner, Changed: var changed } => new(
                owner.Read.Bind(dictionary => IO.lift(dictionary.Find<T>(key.Identifier))).Map(held => held.Filter(Holds(rule)).IfNone(fallback)),
                value => Refused(rule, key, value) >> owner.Edit(dictionary => dictionary.Put(key.Identifier, value)),
                changed),
            PreferenceSource.Document or PreferenceSource.Viewport or PreferenceSource.Object => Encoded(source.Text(key), key, fallback, rule),
        };

    public static Preference<Option<T>> Stored<T>(PreferenceSource source, Key key) where T : notnull
        => source switch {
            PreferenceSource.Node { Settings: var node, Hidden: var hidden } => Kept(node, key, hidden, SettingAccess.Of<T>(text => Decoded<T>(key, text))),
            PreferenceSource.Dictionary { Owner: var owner, Changed: var changed } => new(
                owner.Read.Bind(dictionary => IO.lift(dictionary.Find<T>(key.Identifier))),
                value => owner.Edit(dictionary => value.Match(
                    Some: held => dictionary.Put(key.Identifier, held),
                    None: () => Fin.Succ(ignore(dictionary.Remove(key.Identifier))))),
                changed),
            PreferenceSource.Document or PreferenceSource.Viewport or PreferenceSource.Object => Texted<T>(source.Text(key), key),
        };

    public static Preference<T> Of<T>(IO<T> read, Func<T, IO<Unit>> write, Option<HostEvent<Unit>> changed = default) where T : notnull => new(read, write, changed);

    public static Preference<T> Shared<T>(RhinoDoc doc, object key, Preference<T> target) where T : notnull
        => doc.RuntimeData.GetValue((typeof(Preference<T>), key), _ => target);

    // --- [LIFECYCLE]

    public static IO<IO<Unit>> Swap(params Seq<IO<IO<Unit>>> swaps)
        => swaps.Fold(
                IO.pure(Seq<IO<Unit>>()),
                static (applied, swap) => applied.Bind(done => swap.Map(restore => restore.Cons(done))
                    .Catch(error => Products.Each(IO.fail<Unit>(error).Cons(done)).Map(_ => done))))
            .Map(static restores => Products.Each(restores).Map(unit));

    public static IO<Unit> Hold(params Seq<IO<IO<Unit>>> swaps) => Swap(swaps).Bind(Products.Released).Scoped();

    // --- [CODING]

    internal static Fin<T> Decoded<T>(Key key, string text) => DictionaryCodec.Decoded(key.Identifier, () => JsonSerializer.Deserialize<T>(text, DictionaryCodec.Options));

    internal static string Serialized<T>(T value) => JsonSerializer.Serialize(value, DictionaryCodec.Options);

    private static Fin<T> Recalled<T>(Key key, T fallback, string text) where T : notnull
        => DictionaryCodec.Decoded(key.Identifier, () => JsonNode.Parse(text)).Bind(node => ValueSet.Keyed([key.Identifier], node).Recalled(key.Identifier, fallback));

    // --- [STORES]

    private static Preference<T> Registered<T>(
        SettingsNode node, Key key, bool hidden, T fallback, Option<Func<T, bool>> rule, SettingAccess<T> access, ConditionalWeakTable<PersistentSettings, PersistentSettings> registered)
        where T : notnull
        => new(
            Opened(node, key, hidden, fallback, rule, access, registered).Map(settings => access.Read(settings, key.Identifier).Filter(Holds(rule)).IfNone(fallback)),
            value => Refused(rule, key, value)
                >> Opened(node, key, hidden, fallback, rule, access, registered).Bind(settings => node.Written(settings, key, access, Some(value), hidden)),
            Some(node.Saved));

    private static IO<PersistentSettings> Opened<T>(
        SettingsNode node, Key key, bool hidden, T fallback, Option<Func<T, bool>> rule, SettingAccess<T> access, ConditionalWeakTable<PersistentSettings, PersistentSettings> registered)
        where T : notnull
        => from settings in node.Created
           from fresh in IO.lift(() => registered.TryAdd(settings, settings))
           from known in when(fresh, access.Registered(settings, key.Identifier, fallback, rule, hidden)).As()
           select settings;

    private static Preference<Option<T>> Kept<T>(SettingsNode node, Key key, bool hidden, SettingAccess<T> access) where T : notnull
        => new(
            node.Existing.Map(found => found.Bind(settings => access.Read(settings, key.Identifier) || access.Default(settings, key.Identifier))),
            value => node.Created.Bind(settings => node.Written(settings, key, access, value, hidden)),
            Some(node.Saved));

    private static Preference<T> Encoded<T>(Preference<Option<string>> text, Key key, T fallback, Option<Func<T, bool>> rule) where T : notnull
        => new(
            text.Read.Bind(held => IO.lift(held.Traverse(stored => Recalled(key, fallback, stored)).As())).Map(held => held.Filter(Holds(rule)).IfNone(fallback)),
            value => Refused(rule, key, value) >> text.Write(Conversions.Present(!Conversions.Same(value, fallback), value).Map(static held => Serialized(held))),
            Some(text.Signal));

    private static Preference<Option<T>> Texted<T>(Preference<Option<string>> text, Key key) where T : notnull
        => new(
            text.Read.Bind(held => IO.lift(held.Traverse(stored => Decoded<T>(key, stored)).As())),
            value => text.Write(value.Map(static held => Serialized(held))),
            Some(text.Signal));

    private static Func<T, bool> Holds<T>(Option<Func<T, bool>> rule) => value => rule.ForAll(check => check(value));

    private static IO<Unit> Refused<T>(Option<Func<T, bool>> rule, Key key, T value)
        => IO.lift(() => Fault.Unless(rule.ForAll(check => check(value)), RhinoReason.Invalid, (key, value)));
}
