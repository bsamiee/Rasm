using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rasm.UI.Editing;

namespace Rasm.RhinoCommon.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EntryKey(string Owner, Seq<string> Path) {
    private const char Separator = '.';

    public static string TypeOwner(Guid type) => type.ToString("D", CultureInfo.InvariantCulture);

    public static string Name(Seq<string> path) => string.Join(Separator, path);

    public static EntryKey Named(string owner, string name) => new(owner, toSeq(name.Split(Separator)));
}

[JsonConverter(typeof(ValueSetConverter))]
public sealed record ValueSet(HashMap<EntryKey, string> Entries) {

    // --- [STATES]

    public static ValueSet Of(Seq<ValueSet> parts) => new(parts.Fold(HashMap<EntryKey, string>(), static (held, part) => held + part.Entries));

    public static ValueSet Fields<T>(string owner, T record, Seq<string> prefix = default)
        => Keyed(owner.Cons(prefix), JsonSerializer.SerializeToNode(record, DictionaryCodec.Options));

    public Fin<T> Recalled<T>(string owner, T current, Seq<string> prefix = default)
        => Overlay<T>(owner, prefix).Bind(recall => recall(current));

    internal Fin<Func<T, Fin<T>>> Overlay<T>(string owner, Seq<string> prefix = default) {
        Seq<(Seq<string> Path, string Text)> rows = toSeq(Entries.AsIterable())
            .Filter(entry => string.Equals(entry.Key.Owner, owner, StringComparison.Ordinal) && entry.Key.Path.Take(prefix.Count) == prefix)
            .Map(entry => (entry.Key.Path.Skip(prefix.Count), entry.Value))
            .Strict();
        return rows.IsEmpty
            ? Fin.Succ<Func<T, Fin<T>>>(static current => current)
            : DictionaryCodec.Decoded(owner, () => Recall(Grown(rows)));

        Func<T, Fin<T>> Recall(JsonNode? overlay) => current => Recalled(owner, current, overlay);
    }

    internal static Fin<T> Recalled<T>(string owner, T current, JsonNode? overlay)
        => DictionaryCodec.Decoded(owner, () =>
            Merged(JsonSerializer.SerializeToNode(current, DictionaryCodec.Options), overlay).Deserialize<T>(DictionaryCodec.Options));

    // --- [TEXT]

    public string Text() => JsonSerializer.Serialize(this, ValueSetContext.Default.ValueSet);

    public static Fin<ValueSet> Read([StringSyntax(StringSyntaxAttribute.Json)] string text)
        => DictionaryCodec.Decoded(nameof(ValueSet), () => JsonSerializer.Deserialize(text, ValueSetContext.Default.ValueSet));

    // --- [SETS]

    public ValueSet Scoped(Option<IterableNE<EntryKey>> keys) => keys.Match(Some: held => new ValueSet(Entries.Intersect(held)), None: () => this);

    public ValueSet Over(ValueSet current, HashSet<EntryKey> locks) => new(Entries.Except(locks) + current.Entries);

    public ValueDiff Diff(ValueSet after)
        => new(Entries.Union<string, Change<string>>(after.Entries,
                static (_, held) => Change<string>.Removed(held),
                static (_, recalled) => Change<string>.Added(recalled),
                static (_, held, recalled) => ValueDiff.Between(held, recalled))
            .Filter(static change => change.HasChanged));

    // --- [TREES]

    internal JsonObject Tree => Branch(toSeq(Entries.AsIterable()).Map(static entry => (entry.Key.Owner.Cons(entry.Key.Path), entry.Value)));

    internal static ValueSet Keyed(Seq<string> path, JsonNode? node)
        => path.IsEmpty && node is not JsonObject
            ? throw new JsonException(nameof(ValueSet))
            : new(toHashMap(Leaves(node, path).Map(static leaf => (new EntryKey(leaf.Path[0], leaf.Path.Tail), leaf.Text))));

    private static Seq<(Seq<string> Path, string Text)> Leaves(JsonNode? node, Seq<string> path)
        => node is JsonObject branch && (path.IsEmpty || branch.Count > 0)
            ? toSeq(branch).Bind(child => Leaves(child.Value, path.Add(child.Key)))
            : Seq((path, node?.ToJsonString() ?? "null"));

    private static JsonNode? Grown(Seq<(Seq<string> Path, string Text)> rows)
        => rows switch {
            [{ Path.IsEmpty: true, Text: var text }] => JsonNode.Parse(text),
            _ when rows.Exists(static row => row.Path.IsEmpty) => throw new JsonException("A setting contains both a value and child fields"),
            _ => Branch(rows),
        };

    private static JsonObject Branch(Seq<(Seq<string> Path, string Text)> rows)
        => new(rows.GroupBy(static row => row.Path[0], StringComparer.Ordinal)
            .OrderByDescending(static group => group.Key.StartsWith('$'))
            .ThenBy(static group => group.Key, StringComparer.Ordinal)
            .Select(static group => System.Collections.Generic.KeyValuePair.Create(group.Key, Grown(toSeq(group).Map(static row => (row.Path.Tail, row.Text))))));

    private static JsonNode? Merged(JsonNode? held, JsonNode? stored)
        => (held, stored) is (JsonObject kept, JsonObject read) && read.Where(static entry => entry.Key.StartsWith('$')).All(entry => JsonNode.DeepEquals(kept[entry.Key], entry.Value))
            ? new JsonObject(kept.Select(static entry => entry.Key).Union(read.Select(static entry => entry.Key), StringComparer.Ordinal)
                .Select(key => System.Collections.Generic.KeyValuePair.Create(key, read.ContainsKey(key) ? Merged(kept[key], read[key]) : kept[key]?.DeepClone())))
            : stored?.DeepClone();
}

[JsonConverter(typeof(ValueDiffConverter))]
public sealed record ValueDiff(HashMap<EntryKey, Change<string>> Changes) {
    public static ValueDiff Unchanged { get; } = new(HashMap<EntryKey, Change<string>>());

    public ValueSet Before() => Recalled(Prior);

    public ValueSet After() => Recalled(static change => change.ToOption());

    public ValueDiff Inverse() => new(Changes.Map(static change => Between(change.ToOption(), Prior(change))));

    public ValueDiff Then(ValueDiff later)
        => new(Changes.Union(later.Changes, static (_, earlier, next) => Between(Prior(earlier), next.ToOption())).Filter(static change => change.HasChanged));

    public static ValueDiff Together(Seq<ValueDiff> diffs) => new(diffs.Fold(Unchanged.Changes, static (earlier, later) => earlier + later.Changes));

    internal static Change<string> Between(string before, string after)
        => string.Equals(before, after, StringComparison.Ordinal) ? Change<string>.None : Change<string>.Mapped(before, after);

    private static Change<string> Between(Option<string> before, Option<string> after)
        => before.Match(
            Some: held => after.Match(Some: written => Between(held, written), None: () => Change<string>.Removed(held)),
            None: () => after.Match(Some: Change<string>.Added, None: static () => Change<string>.None));

    private static Option<string> Prior(Change<string> change)
        => change switch {
            EntryRemoved<string> removed => removed.OldValue,
            EntryMapped<string, string> mapped => mapped.From,
            _ => None,
        };

    private ValueSet Recalled(Func<Change<string>, Option<string>> text)
        => new(toHashMap(toSeq(Changes.AsIterable()).Choose(entry => text(entry.Value).Map(held => (entry.Key, held)))));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed record ValueBinding(ValueSet Defaults, IO<ValueSet> Capture, Func<ValueSet, IO<(ValueDiff Diff, IO<IO<Unit>> Swap)>> Prepare) {
    public static ValueBinding Of<T>(string owner, T @default, StateSource<T> state) where T : notnull {
        IO<Seq<T>> targets = state.Read.Bind(rows => IO.lift(Fault.Unless(!rows.IsEmpty, RhinoReason.Missing, owner).Map(_ => rows.Strict())));

        return new(
            ValueSet.Fields(owner, @default),
            targets.Map(rows => ValueSet.Fields(owner, rows[0])),
            incoming => from before in targets
                        from recall in IO.lift(incoming.Overlay<T>(owner))
                        from edits in IO.lift(before.Distinct().TraverseM(value => recall(value).Map(next => (Before: value, After: next))).As())
                        let first = edits[0]
                        let diff = ValueSet.Fields(owner, first.Before).Diff(ValueSet.Fields(owner, first.After))
                        select (diff, Swap(before, edits)));

        IO<IO<Unit>> Swap(Seq<T> before, Seq<(T Before, T After)> edits) {
            HashMap<T, T> next = toHashMap(edits);
            return edits.ForAll(static edit => Preference.Same(edit.Before, edit.After))
                ? IO.pure(unitIO)
                : Preference.Exchange(state.Write(new Commit<T>(owner, Target)), state.Read.Bind(Restore));

            Fin<T> Target(T value)
                => next.Find(value).Match(
                    Some: static Fin<T> (prepared) => prepared,
                    None: () => {
                        ValueSet fields = ValueSet.Fields(owner, value);
                        return edits.Find(edit => ValueSet.Fields(owner, edit.Before) == fields)
                            .Map(static edit => edit.After).ToFin(Fault.Of(RhinoReason.Mismatched, owner));
                    });

            IO<Unit> Restore(Seq<T> current) {
                Seq<(T First, T Second)> pairs = current.Zip(before).Strict();
                return (current.Count == before.Count, current == before) switch {
                    (false, _) => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, owner)),
                    (true, true) => unitIO,
                    (true, false) => IO.lift(Fault.Unless(pairs.ForAll(pair =>
                            Same(pair.First, pair.Second) || next.Find(pair.Second).Exists(value => Same(pair.First, value))), RhinoReason.Mismatched, owner))
                        .Bind(_ => state.Write(new Commit<T>(owner, value => Original(pairs, value)))),
                };
            }
        }

        bool Same(T left, T right) => Preference.Same(left, right) || ValueSet.Fields(owner, left) == ValueSet.Fields(owner, right);

        Fin<T> Original(Seq<(T First, T Second)> pairs, T value)
            => pairs.Find(pair => ReferenceEquals(value, pair.First)).Map(static pair => pair.Second).Match(
                Some: static Fin<T> (prior) => prior,
                None: () => pairs.Filter(pair => Same(value, pair.First)).Map(static pair => pair.Second).Distinct() switch {
                    [var prior] => Fin.Succ(prior),
                    _ => Fault.Of(RhinoReason.Mismatched, owner),
                });
    }
}

public sealed record BindingGroup(Seq<ValueBinding> Bindings) {
    public Seq<EntryKey> Keys => Bindings.Bind(static binding => toSeq(binding.Defaults.Entries.Keys));

    public ValueSet Defaults => ValueSet.Of(Bindings.Map(static binding => binding.Defaults));

    public IO<ValueSet> Capture => Products.Each(Bindings.Map(static binding => binding.Capture)).Map(ValueSet.Of);

    public IO<ValueDiff> Apply(ValueSet incoming, HashSet<EntryKey> locks) => Swap(incoming, locks).Map(static applied => applied.Diff);

    internal IO<(ValueDiff Diff, IO<Unit> Restore)> Swap(ValueSet incoming, HashSet<EntryKey> locks) {
        ILookup<string, (EntryKey Key, string Value)> unlocked = incoming.Entries.Except(locks).AsIterable()
            .ToLookup(static row => row.Key.Owner, static row => (row.Key, row.Value), StringComparer.Ordinal);
        return (from binding in Bindings
                let owners = toSeq(binding.Defaults.Entries.Keys).Map(static key => key.Owner).Distinct()
                let fields = toHashMap(owners.Bind(owner => toSeq(unlocked[owner])))
                where !fields.IsEmpty
                select binding.Prepare(new ValueSet(fields)))
            .MapM(static prepare => prepare)
            .Bind(edits => {
                ValueDiff diff = ValueDiff.Together(edits.Map(static edit => edit.Diff));
                return Preference.Swap(edits.Map(static edit => edit.Swap)).Map(restore => (diff, restore));
            });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed class ValueSetConverter : JsonConverter<ValueSet> {
    public override ValueSet Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => ValueSet.Keyed([], JsonSerializer.Deserialize(ref reader, ValueSetContext.Default.JsonObject));

    public override void Write(Utf8JsonWriter writer, ValueSet value, JsonSerializerOptions options) => value.Tree.WriteTo(writer, options);
}

internal sealed class ValueDiffConverter : JsonConverter<ValueDiff> {
    public override ValueDiff Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<ValueSet[]>(ref reader, options) is [{ } before, { } after]
            ? before.Diff(after)
            : throw new JsonException($"{nameof(ValueDiff)} holds no values before and after");

    public override void Write(Utf8JsonWriter writer, ValueDiff value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, new[] { value.Before(), value.After() }, options);
}

[JsonSourceGenerationOptions(JsonSerializerDefaults.Strict, WriteIndented = true)]
[JsonSerializable(typeof(ValueSet))]
[JsonSerializable(typeof(JsonObject))]
internal sealed partial class ValueSetContext : JsonSerializerContext;
