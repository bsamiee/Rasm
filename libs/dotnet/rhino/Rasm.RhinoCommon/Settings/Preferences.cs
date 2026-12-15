using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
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
        => Keyed(source, key, Some(fallback), rule).Map(held => held.IfNone(fallback), static value => Some(value));

    public static Preference<Option<T>> Stored<T>(PreferenceSource source, Key key) where T : notnull => Keyed<T>(source, key, None, None);

    public static Preference<TState> Of<TState>(PreferenceSource source, Seq<Property<TState>> properties, TState fallback) where TState : notnull {
        Seq<Member<TState>> members = properties
            .Choose(property => property.GetType().GenericTypeArguments switch {
                [_, var value] => StateShape.Of(value).Read(new Opener<TState>(source, property, fallback)),
                _ => None,
            })
            .Strict();
        return new(
            members.FoldM(fallback, static (state, member) => member.Recall(state)),
            state => members.MapM(member => member.Keep(state)).Map(static _ => unit),
            Some(Monoid.combine(members.Map(static member => member.Changed))));
    }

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

    internal static Fin<T> Decoded<T>(Key key, Option<T> fallback, string text) where T : notnull
        => fallback.Match(
            Some: rest => DictionaryCodec.Decoded(key.Identifier, () => JsonNode.Parse(text)).Bind(node => ValueSet.Keyed([key.Identifier], node).Recalled(key.Identifier, rest)),
            None: () => DictionaryCodec.Decoded(key.Identifier, () => JsonSerializer.Deserialize<T>(text, DictionaryCodec.Options)));

    internal static string Serialized<T>(T value) => JsonSerializer.Serialize(value, DictionaryCodec.Options);

    // --- [STORES]

    private static Preference<Option<T>> Keyed<T>(PreferenceSource source, Key key, Option<T> fallback, Option<Func<T, bool>> rule) where T : notnull
        => source switch {
            PreferenceSource.Node { Settings: var node, Hidden: var hidden } => Settled(node, key, hidden, fallback, rule),
            PreferenceSource.Dictionary { Owner: var owner, Changed: var changed } => new(
                owner.Read.Bind(dictionary => IO.lift(dictionary.Find<T>(key.Identifier))).Map(held => held.Filter(Holds(rule))),
                value => Refused(rule, key, value) >> owner.Edit(dictionary => value.Match(
                    Some: held => dictionary.Put(key.Identifier, held),
                    None: () => Fin.Succ(ignore(dictionary.Remove(key.Identifier))))),
                changed),
            PreferenceSource.Document { Doc: var doc, Section: var section } => Texted(key, fallback, rule, new(
                UserText.Read(doc, Some(section)).Map(held => held.Find(key.Identifier)),
                text => UserText.Write(doc, Edits(key, text), Some(section)),
                Some(DocumentEvents.UserTextChanged.In(doc).Signal))),
            PreferenceSource.Viewport { Doc: var doc, Target: var target } => Texted(key, fallback, rule, Viewports.Member(
                doc,
                target,
                port => UserText.Read(port).Map(held => held.Find(key.Identifier)),
                (port, text) => UserText.Write(port, Edits(key, text)) >> IO.lift(() => ignore(doc.Modified = true)))),
            PreferenceSource.Object { Doc: var doc, Id: var id } => Texted(key, fallback, rule, new(
                Found(doc, id).Bind(static found => UserText.Read(found)).Map(held => held.Find(key.Identifier)),
                text => Found(doc, id).Bind(found => UserText.Write(found, Edits(key, text))),
                Some(DocumentEvents.AttributesChanged.In(doc).Choose(args => Conversions.Present(args.RhinoObject.Id == id, unit))))),
        };

    private static Preference<Option<T>> Settled<T>(SettingsNode node, Key key, bool hidden, Option<T> fallback, Option<Func<T, bool>> rule) where T : notnull {
        SettingAccess<T> access = SettingAccess.Of<T>(text => Decoded(key, fallback, text));
        ConditionalWeakTable<PersistentSettings, PersistentSettings> registered = new();
        IO<PersistentSettings> opened =
            from settings in node.Created
            from fresh in IO.lift(() => registered.TryAdd(settings, settings))
            from known in when(fresh, fallback.Traverse(rest => access.Registered(settings, key.Identifier, rest, rule, hidden)).As().Map(static _ => unit)).As()
            select settings;
        return new(
            fallback.Match(Some: _ => opened.Map(static settings => Some(settings)), None: () => node.Existing)
                .Map(found => found.Bind(settings => access.Get(settings, key.Identifier) || access.Default(settings, key.Identifier)).Filter(Holds(rule))),
            value => Refused(rule, key, value) >> opened.Bind(settings => node.Written(settings, key, access, value, hidden)),
            Some(node.Saved));
    }

    private static Preference<Option<T>> Texted<T>(Key key, Option<T> fallback, Option<Func<T, bool>> rule, Preference<Option<string>> text) where T : notnull
        => new(
            text.Read.Bind(held => IO.lift(held.Traverse(stored => Decoded(key, fallback, stored)).As())).Map(held => held.Filter(Holds(rule))),
            value => Refused(rule, key, value) >> text.Write(value.Filter(held => !fallback.Exists(rest => Conversions.Same(rest, held))).Map(static held => Serialized(held))),
            Some(text.Signal));

    private static IO<RhinoObject> Found(RhinoDoc doc, Guid id) => IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id));

    private static HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> Edits(Key key, Option<string> text)
        => HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((key.Identifier, text));

    private static Func<T, bool> Holds<T>(Option<Func<T, bool>> rule) => value => rule.ForAll(check => check(value));

    private static IO<Unit> Refused<T>(Option<Func<T, bool>> rule, Key key, Option<T> value)
        => IO.lift(() => Fault.Unless(value.ForAll(Holds(rule)), RhinoReason.Invalid, (key, value)));
}

file sealed record Member<TState>(Func<TState, IO<TState>> Recall, Func<TState, IO<Unit>> Keep, HostEvent<Unit> Changed) where TState : notnull;

file sealed record Opener<TState>(PreferenceSource Source, Property<TState> Property, TState Fallback) : IShapeReader<Option<Member<TState>>> where TState : notnull {
    public Option<Member<TState>> Read<T>() where T : notnull
        => from typed in Conversions.Cast<Property<TState, T>>(Property).ToOption()
           from write in typed.Write
           from rest in typed.Read(Fallback)
           let stored = Preference.Of(Source, typed.Key, rest)
           select new Member<TState>(
               state => stored.Read.Bind(value => IO.lift(write(state, value))),
               state => typed.Read(state).Traverse(value => stored.Write(value)).As().Map(static _ => unit),
               stored.Signal);
}
