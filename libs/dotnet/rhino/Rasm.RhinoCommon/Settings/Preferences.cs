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

namespace Rasm.RhinoCommon.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PreferenceSource {
    public sealed record Node(SettingsNode Settings, bool Hidden = false) : PreferenceSource {
        internal void Conceal(PersistentSettings settings, string name) {
            if (Hidden)
                settings.HideSettingFromUserInterface(name);
        }

        internal Preference<Option<T>> Open<T>(
            string name, Option<T> fallback, Option<Func<T, bool>> rule, Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull {
            SettingAccess<T> access = SettingAccess.Of(text => Preference.Decoded(name, fallback, text, migrations));
            ConditionalWeakTable<SettingValue, SettingValue> registered = [];
            IO<PersistentSettings> opened = fallback.Match(
                Some: value => Settings.Created.Map(settings => {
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
                None: () => Settings.Created);
            IO<Option<PersistentSettings>> read = fallback.IsSome ? opened.Map(static settings => Some(settings)) : Settings.Existing;
            return new(
                read.Bind(found => IO.lift(() => found.Traverse(settings => access.ReadFrom(settings, name)).As().Map(static value => value.Bind(identity)))).OnMainThread,
                value => opened.Bind(settings => Settings.Write(settings, name, access, value, this)).OnMainThread,
                Settings.Saved);
        }
    }

    public sealed record Document(RhinoDoc Doc, KeyName Section) : PreferenceSource;

    public sealed record Viewport(RhinoDoc Doc, ViewportTarget Target) : PreferenceSource;

    public sealed record Object(RhinoDoc Doc, Guid Id) : PreferenceSource;

    public sealed record Attached(DictionaryOwner Owner, Option<HostEvent<Unit>> Changed = default) : PreferenceSource;

    public static implicit operator PreferenceSource(SettingsNode settings) => new Node(settings);
}

public sealed class Preference<T> where T : notnull {
    private sealed record Layer(Atom<T> Shown, T Applied, T Prior);

    private readonly Func<T, T, bool> _same;
    private readonly Ref<Seq<Layer>> _layers = Ref(Seq<Layer>());
    private readonly Option<IO<Unit>> _reset;

    internal Preference(IO<T> read, Func<T, IO<Unit>> write, HostEvent<Unit> signal, Option<T> fallback = default, Option<IO<Unit>> reset = default,
        Option<Func<T, T, bool>> same = default) {
        (Read, Store, Signal, _same) = (read, write, signal, same.IfNone(static () => Preference.Same));
        _reset = reset || fallback.Map(value => Write(value));
    }

    public IO<T> Read { get; }
    internal Func<T, IO<Unit>> Store { get; }

    public IO<Unit> Reset => _reset.IfNone(static () => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, typeof(Preference<T>))));

    public HostEvent<Unit> Signal { get; }

    public StateSource<T> State
        => StateSource.Of(Read, Signal.Feed,
            commit => Read.Bind(held => IO.lift(commit.Change(held)).Bind(next => Swap(held, next))).Map(unit));

    public Preference<TOut> Map<TOut>(Func<T, TOut> to, Func<TOut, T> from) where TOut : notnull
        => new(Read.Map(to), value => Write(from(value)), Signal, reset: _reset);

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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Preference {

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
            reset: Some(opened.Bind(static held => held.Reset)));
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
            fallback: Some(fallback));
    }

    public static Preference<Option<T>> Stored<T>(PreferenceSource source, Key key) where T : notnull => Open<T>(source, key.Identifier, None, None);

    public static Preference<TState> Of<TState>(PreferenceSource source, Seq<Property<TState>> properties, TState fallback) where TState : notnull {
        Seq<Member<TState>> members = properties
            .Choose(property => property.Open(new Opener<TState>(source, property, fallback))).Strict();
        return new(
            members.FoldM(fallback, static (state, member) => member.Recall(state)),
            state => Swap(members.Map(member => member.Keep(state))).Map(unit),
            Monoid.combine(members.Map(static member => member.Changed)),
            fallback: Some(fallback));
    }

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

    internal static Fin<T> Decoded<T>(string name, Option<T> fallback, string text, Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull
        => fallback.IsNone && migrations.IsEmpty
            ? DictionaryCodec.Decoded(name, () => JsonSerializer.Deserialize<T>(text, DictionaryCodec.Options))
            : DictionaryCodec.Decoded(name, () => JsonNode.Parse(text))
                .Bind(node => migrations.FoldM(node, static (current, step) => step(current)).As())
                .Bind(node => fallback.Match(
                    Some: rest => ValueSet.Recalled(name, rest, node),
                    None: () => DictionaryCodec.Decoded(name, () => node.Deserialize<T>(DictionaryCodec.Options))));

    // --- [STORES]

    private static Preference<Option<T>> Open<T>(
        PreferenceSource source, string name, Option<T> fallback, Option<Func<T, bool>> rule, Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull {
        IO<Option<string>> Read(TextOwner owner, Option<KeyName> section = default) => UserText.Read(owner, section).Map(rows => rows.Find(name));
        IO<Unit> Write(TextOwner owner, Option<string> value, Option<KeyName> section = default)
            => UserText.Write(owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((name, value)), section);

        Preference<Option<T>> Text(Preference<Option<string>> text)
            => new(
                text.Read.Bind(held => IO.lift(held.Traverse(stored => Decoded(name, fallback, stored, migrations)).As())),
                value => text.Store(value.Filter(held => !fallback.Exists(rest => Same(rest, held))).Map(static held => JsonSerializer.Serialize(held, DictionaryCodec.Options))),
                text.Signal);

        return source switch {
            PreferenceSource.Node node => node.Open(name, fallback, rule, migrations),
            PreferenceSource.Attached { Owner: var owner, Changed: var changed } => Of(
                owner.Read.Bind(dictionary => IO.lift(dictionary.Find<T>(name))),
                value => owner.Edit(dictionary => value.Match(
                    Some: held => dictionary.Put(name, held),
                    None: () => Fault.Unless(!dictionary.ContainsKey(name) || dictionary.Remove(name), RhinoReason.Unwritable, name))),
                changed),
            PreferenceSource.Document { Doc: var doc, Section: var section } => Text(new(
                Read(doc, Some(section)), text => Write(doc, text, Some(section)), DocumentEvents.UserTextChanged.In(doc).Signal())),
            PreferenceSource.Viewport { Doc: var doc, Target: var target } => Text(Viewports.Member(
                doc, target, port => Read(port), (port, text) => Write(port, text) >> IO.lift(() => ignore(doc.Modified = true)))),
            PreferenceSource.Object { Doc: var doc, Id: var id } => Text(ObjectText(doc, id)),
        };

        Preference<Option<string>> ObjectText(RhinoDoc doc, Guid id) {
            IO<Rhino.DocObjects.RhinoObject> found = IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id));
            return new(
                found.Bind(item => Read(item)),
                text => found.Bind(item => Write(item, text)),
                DocumentEvents.AttributesChanged.In(doc).Choose(args => Conversions.Present(args.RhinoObject.Id == id, unit)));
        }
    }

    private sealed record Member<TState>(Func<TState, IO<TState>> Recall, Func<TState, IO<IO<Unit>>> Keep, HostEvent<Unit> Changed);

    private sealed record Opener<TState>(PreferenceSource Source, Property<TState> Property, TState Fallback) : IShapeReader<Option<Member<TState>>> where TState : notnull {
        public Option<Member<TState>> Read<T>() where T : notnull
            => from typed in Conversions.Cast<Property<TState, T>>(Property).ToOption()
               from write in typed.Write
               from rest in typed.Read(Fallback)
               let stored = Of(Source, typed.Key, rest)
               select new Member<TState>(
                   state => stored.Read.Bind(value => IO.lift(write(state, value))),
                   state => typed.Read(state).Match(Some: stored.Swap, None: static () => IO.pure(unitIO)),
                   stored.Signal);
    }
}
