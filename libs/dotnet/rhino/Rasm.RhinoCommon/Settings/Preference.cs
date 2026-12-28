using System.Collections.Generic;
using System.ComponentModel;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using LanguageExt.ClassInstances;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union PreferenceSource(SettingsNode, DictionaryOwner, Func<string, Preference<Option<string>>>) {
    public static PreferenceSource Of(RhinoDoc doc, KeyName section)
        => Text(name => new(
            Entry(doc, name, Some(section)), text => Write(doc, name, text, Some(section)), DocumentEvents.UserTextChanged.In(doc).Signal()));

    public static PreferenceSource Of(RhinoDoc doc, ViewportTarget target)
        => Text(name => Viewports.Member(
            doc, target, port => Entry(port, name), (port, text) => Write(port, name, text) >> IO.lift(() => ignore(doc.Modified = true))));

    public static PreferenceSource Of(RhinoDoc doc, Guid id)
        => Text(name => {
            IO<RhinoObject> found = IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id));
            return new(
                found.Bind(item => Entry(item, name)),
                text => found.Bind(item => Write(item, name, text)),
                DocumentEvents.AttributesChanged.In(doc).Choose(args => Conversions.Present(args.RhinoObject.Id == id, unit)));
        });

    private static PreferenceSource Text(Func<string, Preference<Option<string>>> open) => open;

    private static IO<Option<string>> Entry(TextOwner owner, string name, Option<KeyName> section = default)
        => UserText.Read(owner, section).Map(rows => rows.Find(name));

    private static IO<Unit> Write(TextOwner owner, string name, Option<string> value, Option<KeyName> section = default)
        => UserText.Write(owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((name, value)), section);
}

public sealed class Preference<T> where T : notnull {
    private sealed record Layer(Atom<T> Shown, T Applied, T Prior);

    private readonly Func<T, T, bool> _same;
    private readonly Ref<Seq<Layer>> _layers = Ref(Seq<Layer>());
    private readonly Option<IO<Unit>> _reset;

    internal Preference(IO<T> read, Func<T, IO<Unit>> write, HostEvent<Unit> signal, Option<T> fallback = default, Option<IO<Unit>> reset = default,
        Option<Func<T, T, bool>> same = default, Option<IO<Seq<(Key Setting, Error Reason)>>> refused = default) {
        (Read, Store, Signal, _same) = (read, write, signal, same.IfNone(static () => Preference.Same));
        Refused = refused.IfNone(static () => IO.pure(Seq<(Key Setting, Error Reason)>()));
        _reset = reset || fallback.Map(write);
    }

    public IO<T> Read { get; }

    [Description("The stored values this version cannot read or holds outside their limits, each with its reason. Read has the default in their place")]
    public IO<Seq<(Key Setting, Error Reason)>> Refused { get; }

    internal Func<T, IO<Unit>> Store { get; }

    public IO<Unit> Reset => _reset.IfNone(static () => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, typeof(Preference<T>))));

    public HostEvent<Unit> Signal { get; }

    public StateSource<T> State
        => StateSource.Of(Read, Signal.Feed,
            commit => Read.Bind(held => IO.lift(commit.Change(held)).Bind(next => Swap(held, next))).Map(unit));

    public Preference<TOut> Map<TOut>(Func<T, TOut> to, Func<TOut, T> from) where TOut : notnull
        => new(Read.Map(to), value => Write(from(value)), Signal, reset: _reset, refused: Some(Refused));

    public IO<Unit> Changed(Func<T, IO<Unit>> react) => Signal.Within(_ => Read.Bind(react));

    public IO<Unit> Write(T value) => Swap(value).Map(unit);

    public IO<IO<Unit>> Swap(T value) => Read.Bind(prior => Swap(prior, value));

    private IO<IO<Unit>> Swap(T prior, T value)
        => _same(prior, value)
            ? IO.pure(unitIO)
            : Preference.Exchange(Store(value), Read.Bind(current => _same(current, prior) ? unitIO : Store(prior)));

    // --- [HOLDS]

    public IO<Unit> Held(T value) => Held(Atom(value));

    public IO<Unit> Held(Atom<T> shown)
        => Scopes.Acquired(Written(shown, shown.Value, claim: true).Map(_ => shown), Released)
            .Bind(held => HostEvent.Of(held).Within(value => Written(held, value, claim: false)));

    private IO<Unit> Written(Atom<T> shown, T value, bool claim)
        => Read.Bind(live => {
            Seq<Layer> held = _layers.Value;
            Seq<Layer> active = held.Last.Exists(layer => _same(live, layer.Applied)) ? held : [];
            bool top = active.Last.Exists(layer => ReferenceEquals(layer.Shown, shown));
            return when(top || claim, (_same(live, value) ? IO.pure(live) : Write(value) >> Read)
                .Bind(applied => _layers.Exchange(_ => top
                    ? active.Init.Add(active[^1] with { Applied = applied })
                    : Without(active, shown).Add(new Layer(shown, applied, live))).Map(unit))).As();
        }).OnMainThread;

    private IO<Unit> Released(Atom<T> shown)
        => _layers.Exchange(held => Without(held, shown)).Bind(prior => prior.Last.Filter(top => ReferenceEquals(top.Shown, shown)).Traverse(top =>
            Read.Bind(live => _same(live, top.Applied)
                ? _same(live, top.Prior) ? unitIO : Write(top.Prior)
                : _layers.Exchange(static _ => []).Map(unit))).As().Map(unit)).OnMainThread.Uninterrupted;

    private static Seq<Layer> Without(Seq<Layer> layers, Atom<T> shown)
        => layers.Map(static (layer, index) => (Layer: layer, Index: index)).Filter(row => ReferenceEquals(row.Layer.Shown, shown)).Head.Match(
            Some: row => layers.Take(row.Index).Concat(layers.Skip(row.Index + 1)
                .Map((layer, position) => position is 0 ? layer with { Prior = row.Layer.Prior } : layer)).Strict(),
            None: () => layers);
}

[Description("A setting that stands for one member of a larger value")]
public sealed record PreferenceMember<TState> {
    internal PreferenceMember(Key key, Func<TState, IO<TState>> recall, Func<TState, IO<IO<Unit>>> keep, HostEvent<Unit> changed) => (Key, Recall, Keep, Changed) = (key, recall, keep, changed);

    public Key Key { get; }
    internal Func<TState, IO<TState>> Recall { get; }
    internal Func<TState, IO<IO<Unit>>> Keep { get; }
    internal HostEvent<Unit> Changed { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Preference {
    private const string Version = "$version";
    private const string Contents = "$value";

    // --- [SOURCES]

    private static class CurrentValues<T> where T : notnull {
        internal static readonly ConditionalWeakTable<HostSession, AtomHashMap<string, Lazy<Preference<T>>>> s_entries = [];
    }

    public static Preference<T> Current<T>(
        T fallback, Option<Key> key = default, Option<Func<T, bool>> rule = default, Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull {
        Key named = key.IfNone(static () => new Key.Named(typeof(T).Name));
        IO<Preference<T>> opened = IO.lift(() =>
            from owner in Session.Current
            from node in SettingsNode.For(owner)
            let entries = CurrentValues<T>.s_entries.GetValue(owner, static _ => AtomHashMap<string, Lazy<Preference<T>>>())
            select entries.FindOrAdd(named.Identifier, () => new Lazy<Preference<T>>(() => Of(node, named, fallback, rule, migrations))).Value);
        return new(
            opened.Bind(static held => held.Read),
            value => opened.Bind(held => held.Store(value)),
            new HostEvent<Unit>(named.Identifier, deliver => opened.Bind(held => held.Signal.Subscribe(deliver))),
            reset: Some(opened.Bind(static held => held.Reset)),
            refused: Some(opened.Bind(static held => held.Refused)));
    }

    public static Preference<T> Of<T>(
        PreferenceSource source, Key key, T fallback, Option<Func<T, bool>> rule = default, Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull {
        string name = key.Identifier;
        Fin<Unit> Valid(T value) => Fault.Unless(rule.ForAll(accept => accept(value)), RhinoReason.Invalid, (key, value));
        Preference<Option<T>> stored = Open(source, name, Some(fallback), rule, migrations);
        return new(
            IO.lift(() => Valid(fallback)).Bind(_ => stored.Read).Map(found => found.Filter(value => rule.ForAll(accept => accept(value))).IfNone(fallback)),
            value => IO.lift(() => Valid(value)).Bind(_ => stored.Store(Some(value))),
            stored.Signal,
            fallback: Some(fallback),
            refused: Some(stored.Refused));
    }

    public static Preference<Option<T>> Stored<T>(PreferenceSource source, Key key) where T : notnull => Open<T>(source, key.Identifier, None, None);

    public static Preference<TState> Of<TState>(PreferenceSource source, Seq<Property<TState>> properties, TState fallback) where TState : notnull {
        Preference<TState> joined = Joined(fallback, properties.Choose(property => property.Open(new Opener<TState>(source, property, fallback))).Strict());
        return new(joined.Read, joined.Store, joined.Signal, fallback: Some(fallback), refused: Some(joined.Refused));
    }

    [Description("One value of settings kept apart, each under a member of it. A setting that cannot be read leaves its member as it starts")]
    public static Preference<TState> Joined<TState>(TState start, params Seq<PreferenceMember<TState>> members) where TState : notnull {
        IO<(TState State, Seq<(Key Setting, Error Reason)> Refused)> recalled = members.FoldM((State: start, Refused: Seq<(Key Setting, Error Reason)>()), static (held, member) =>
            member.Recall(held.State).Map(state => (state, held.Refused))
                | @catch(static error => !error.IsCancellation, error => IO.pure((held.State, held.Refused.Add((member.Key, error))))));
        return new(
            recalled.Map(static held => held.State),
            state => Swap(members.Map(member => member.Keep(state))).Map(unit),
            Monoid.combine(members.Map(static member => member.Changed)).PerTurn().Signal(),
            refused: Some(recalled.Map(static held => held.Refused)));
    }

    public static PreferenceMember<TState> Member<TState, T>(Expression<Func<TState, T>> member, Preference<T> stored) where TState : notnull where T : notnull
        => Member(Property.Of(member), stored);

    public static PreferenceMember<TState> Member<TState, T>(Property<TState, T> member, Preference<T> stored) where TState : notnull where T : notnull
        => new(
            member.Key,
            state => stored.Read.Bind(value => IO.lift(member.Write.ToFin(Fault.Of(RhinoReason.Unwritable, member.Key)).Bind(write => write(state, value)))),
            state => member.Read(state).Match(Some: stored.Swap, None: static () => IO.pure(unitIO)),
            stored.Signal);

    public static Preference<T> Of<T>(IO<T> read, Func<T, IO<Unit>> write, Option<HostEvent<Unit>> changed = default, Option<Func<T, T, bool>> same = default) where T : notnull
        => changed.Match(
            Some: signal => new Preference<T>(read, write, signal, same: same),
            None: () => {
                Atom<uint> writes = Atom(0u);
                return new Preference<T>(read, value => write(value) >> writes.SwapIO(static count => unchecked(count + 1)).Map(unit), HostEvent.Of(writes).Signal(), same: same);
            });

    public static Preference<T> Shared<T>(RhinoDoc doc, object key, Preference<T> target) where T : notnull => doc.RuntimeData.GetValue((typeof(Preference<T>), key), _ => target);

    // --- [LIFECYCLE]

    public static IO<IO<Unit>> Swap(params Seq<IO<IO<Unit>>> swaps)
        => IO.env.Bind(scope => swaps.FoldM(Seq<IO<Unit>>(), (done, swap) => swap.Scoped(Some(scope))
                .Map(restore => restore.Cons(done))
                | @catch(error => Calls.Each(IO.fail<Unit>(error).Cons(done)).Map(_ => done)))
            .Map(static restores => Calls.Each(restores).Map(unit).Uninterrupted)
            .Uninterrupted);

    public static IO<IO<Unit>> Exchange(IO<Unit> write, IO<Unit> restore)
        => write.Map(_ => restore) | @catch(error => restore.Uninterrupted
            .MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<IO<Unit>>(error));

    public static IO<Unit> Hold(params Seq<IO<IO<Unit>>> swaps) => Scopes.Acquired(Swap(swaps), static restore => restore).Map(unit).Scoped();

    // --- [CODING]

    internal static bool Same<T>(T prior, T value)
        => (prior, value) switch {
            (Array left, Array right) => System.Collections.StructuralComparisons.StructuralEqualityComparer.Equals(left, right),
            _ => Conversions.Same(prior, value),
        };

    internal static Fin<(T State, Seq<(Key Setting, Error Reason)> Refused)> Decoded<T>(
        string name, Option<T> fallback, string text, Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull
        => Migrated(name, text, migrations).Bind(node => fallback.Match(
            Some: rest => from read in RhinoJson.Decoded(name, () => RhinoJson.Options.Restored(node, rest))
                          from held in read.Refused.Find(static row => row.Setting is Key.Path { Segments.IsEmpty: true }).Match<Fin<Unit>>(
                              Some: row => Fault.Of(RhinoReason.Unreadable, name, inner: row.Reason), None: static () => unit)
                          select (read.State, read.Refused),
            None: () => RhinoJson.Decoded(name, () => node.Deserialize<T>(RhinoJson.Options)).Map(static held => (State: held, Refused: Seq<(Key Setting, Error Reason)>()))));

    [Description("A value as text that states its version, beside the names of a newer version in the text it takes the place of")]
    internal static string Encoded<T>(string name, T held, Option<string> stored, Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull
        => Versioned(RhinoJson.Options.Stored(held, stored.Bind(text => Migrated(name, text, migrations).ToOption())
            .Map(node => RhinoJson.Options.Restored(node, held).Unknown).IfNone(static () => [])), migrations.Count + 1)?.ToJsonString(RhinoJson.Options) ?? "null";

    private static JsonNode? Versioned(JsonNode? node, int version)
        => version is 1 ? node : new JsonObject([
            KeyValuePair.Create<string, JsonNode?>(Version, version),
            .. node is JsonObject record ? record.Select(static entry => KeyValuePair.Create(entry.Key, entry.Value?.DeepClone())) : [KeyValuePair.Create(Contents, node)],
        ]);

    [Description("The text of an earlier version, taken through each step that followed it. Text that states no version comes from before the first step")]
    private static Fin<JsonNode> Migrated(string name, string text, Seq<Func<JsonNode, Fin<JsonNode>>> migrations)
        => RhinoJson.Decoded(name, () => JsonNode.Parse(text)).BindFail(Fin<JsonNode> (error) => migrations.IsEmpty ? error : JsonValue.Create(text))
            .Bind(node => RhinoJson.Decoded(name, () => Opened(node)))
            .Bind(stated => Raised(stated.Node, stated.Version, migrations));

    internal static Fin<JsonNode> Raised(JsonNode node, int version, Seq<Func<JsonNode, Fin<JsonNode>>> migrations)
        => migrations.Skip(version - 1).FoldM(node, static (current, step) => step(current)).As();

    private static (JsonNode Node, int Version) Opened(JsonNode node) {
        int version = (node as JsonObject)?[Version]?.GetValue<int>() ?? 1;
        return (node is JsonObject stated && stated.Remove(Version) && stated[Contents] is { } inner && stated.Remove(Contents) ? inner : node, version);
    }

    // --- [STORES]

    private static Preference<Option<T>> Open<T>(
        PreferenceSource source, string name, Option<T> fallback, Option<Func<T, bool>> rule, Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull {
        return source switch {
            SettingsNode node => node.Stored(name, fallback, rule, migrations),
            DictionaryOwner owner when !migrations.IsEmpty => Decoding(Open<string>(owner, name, None, None)),
            DictionaryOwner owner => Of(
                owner.Read.Bind(dictionary => IO.lift(dictionary.Find<T>(name))),
                value => owner.Edit(dictionary => value.Match(
                    Some: held => dictionary.Put(name, held),
                    None: () => dictionary.Erase(name))),
                owner.Changed),
            Func<string, Preference<Option<string>>> open => Decoding(open(name)),
        };

        Preference<Option<T>> Decoding(Preference<Option<string>> text) {
            IO<Option<(T State, Seq<(Key Setting, Error Reason)> Refused)>> read =
                text.Read.Bind(held => IO.lift(held.Traverse(stored => Decoded(name, fallback, stored, migrations)).As()));
            return new(
                read.Map(static held => held.Map(static found => found.State)),
                value => text.Read.Bind(stored => text.Store(
                    from held in value
                    let kept = Encoded(name, held, stored, migrations)
                    where !fallback.Exists(rest => Same(rest, held)) || !string.Equals(kept, Encoded(name, held, None, migrations), StringComparison.Ordinal)
                    select kept)),
                text.Signal,
                refused: Some(read.Map(static held => held.Map(static found => found.Refused).IfNone([]))));
        }
    }

    private sealed record Opener<TState>(PreferenceSource Source, Property<TState> Property, TState Fallback) : IShapeReader<Option<PreferenceMember<TState>>> where TState : notnull {
        public Option<PreferenceMember<TState>> Read<T>() where T : notnull
            => from typed in Conversions.Cast<Property<TState, T>>(Property).ToOption()
               where typed.Settable
               from rest in typed.Read(Fallback)
               let stored = Of(Source, typed.Key, rest)
               select new PreferenceMember<TState>(
                   typed.Key,
                   state => stored.Read.Bind(value => IO.lift(typed.Written(state, value))),
                   state => typed.Read(state).Match(
                       Some: value => (stored.Read.Map(static _ => true) | @catch(static error => !error.IsCancellation, static _ => IO.pure(value: false)))
                           .Bind(readable => readable ? stored.Swap(value) : Exchange(stored.Store(value), unitIO)),
                       None: static () => IO.pure(unitIO)),
                   stored.Signal);
    }
}
