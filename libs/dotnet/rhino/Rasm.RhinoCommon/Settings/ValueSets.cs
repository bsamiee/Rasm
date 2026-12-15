using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing;

namespace Rasm.RhinoCommon.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EntryKey(string Owner, Seq<string> Path) {
    private const char Separator = '.';

    public Seq<string> Path { get; init => field = value.Strict(); } = Path.Strict();

    public bool Equals([NotNullWhen(true)] EntryKey? other)
        => other is not null && string.Equals(Owner, other.Owner, StringComparison.Ordinal) && Path.AsSpan().SequenceEqual(other.Path.AsSpan());

    public override int GetHashCode() => HashCode.Combine(Owner, Path.AsSpan().GetDjb2HashCode());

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
        => Under(owner, prefix) switch {
            { IsEmpty: true } => current,
            var rows => DictionaryCodec.Decoded(owner, () =>
                Merged(JsonSerializer.SerializeToNode(current, DictionaryCodec.Options), Grown(rows)).Deserialize<T>(DictionaryCodec.Options)),
        };

    // --- [TEXT]

    public string Text() => JsonSerializer.Serialize(this, ValueSetContext.Default.ValueSet);

    public static Fin<ValueSet> Read([StringSyntax(StringSyntaxAttribute.Json)] string text)
        => DictionaryCodec.Decoded(nameof(ValueSet), () => JsonSerializer.Deserialize(text, ValueSetContext.Default.ValueSet));

    // --- [SETS]

    public ValueSet Scoped(Option<IterableNE<EntryKey>> keys)
        => keys.Match(Some: held => new ValueSet(Entries.Intersect(held)), None: () => this);

    public ValueSet Over(ValueSet current, HashSet<EntryKey> locks)
        => new(Entries.Except(locks) + current.Entries);

    public ValueDiff Diff(ValueSet after)
        => new(Entries.Union<string, Change<string>>(after.Entries,
                static (_, held) => Change<string>.Removed(held),
                static (_, recalled) => Change<string>.Added(recalled),
                static (_, held, recalled) => ValueDiff.Between(held, recalled))
            .Filter(static change => change.HasChanged));

    // --- [TREES]

    internal JsonObject Tree
        => Branch(toSeq(Entries.AsIterable()).Map(static entry => (entry.Key.Owner.Cons(entry.Key.Path), entry.Value)));

    internal static ValueSet Keyed(Seq<string> path, JsonNode? node)
        => new(toHashMap(Leaves(node, path).Map(static leaf => (new EntryKey(leaf.Path[0], leaf.Path.Tail), leaf.Text))));

    private Seq<(Seq<string> Path, string Text)> Under(string owner, Seq<string> prefix)
        => toSeq(Entries.AsIterable())
            .Filter(entry => string.Equals(entry.Key.Owner, owner, StringComparison.Ordinal) && entry.Key.Path.Take(prefix.Count) == prefix)
            .Map(entry => (entry.Key.Path.Skip(prefix.Count), entry.Value))
            .Strict();

    private static Seq<(Seq<string> Path, string Text)> Leaves(JsonNode? node, Seq<string> path)
        => node is JsonObject branch
            ? toSeq(branch).Bind(child => Leaves(child.Value, path.Add(child.Key)))
            : Seq((path, node?.ToJsonString() ?? "null"));

    private static JsonNode? Grown(Seq<(Seq<string> Path, string Text)> rows)
        => rows.Find(static row => row.Path.IsEmpty).Match(
            Some: static row => JsonNode.Parse(row.Text),
            None: () => Branch(rows));

    private static JsonObject Branch(Seq<(Seq<string> Path, string Text)> rows)
        => new(rows.GroupBy(static row => row.Path[0], StringComparer.Ordinal)
            .OrderBy(static group => group.Key, StringComparer.Ordinal)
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

    public static ValueDiff Together(Seq<ValueDiff> diffs)
        => new(diffs.Fold(Unchanged.Changes, static (earlier, later) => earlier + later.Changes));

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

public sealed record ValueBinding(ValueSet Defaults, IO<ValueSet> Capture, Func<ValueSet, IO<IO<ValueDiff>>> Prepare) {
    internal Seq<string> Owners => toSeq(Defaults.Entries.Keys).Map(static key => key.Owner).Distinct().Strict();

    public static ValueBinding Of<TValue>(string owner, TValue @default, StateSource<TValue> state) where TValue : notnull
        => new(
            ValueSet.Fields(owner, @default),
            First(owner, state).Map(held => ValueSet.Fields(owner, held)),
            incoming =>
                from held in First(owner, state)
                from next in IO.lift(incoming.Recalled(owner, held))
                select state.Write(new Commit<TValue>(owner, target => incoming.Recalled(owner, target))).Map(_ => ValueSet.Fields(owner, held).Diff(ValueSet.Fields(owner, next))));

    private static IO<TValue> First<TValue>(string owner, StateSource<TValue> state) where TValue : notnull
        => state.Read.Bind(targets => IO.lift(targets.Head.ToFin(Fault.Of(RhinoReason.Missing, owner))));
}

public sealed record BindingGroup(Seq<ValueBinding> Bindings) {
    public Seq<EntryKey> Keys() => Bindings.Bind(static binding => toSeq(binding.Defaults.Entries.Keys));

    public ValueSet Defaults => ValueSet.Of(Bindings.Map(static binding => binding.Defaults));

    public IO<ValueSet> Capture => Products.Each(Bindings.Map(static binding => binding.Capture)).Map(ValueSet.Of);

    public IO<ValueDiff> Apply(ValueSet incoming, HashSet<EntryKey> locks)
        => from prepared in Prepared(incoming, locks)
           from written in Products.Each(prepared)
           select ValueDiff.Together(written);

    internal IO<Seq<IO<ValueDiff>>> Prepared(ValueSet incoming, HashSet<EntryKey> locks)
        => IO.lift(() => incoming.Entries.AsIterable().Filter(entry => !locks.Contains(entry.Key)).ToLookup(static entry => entry.Key.Owner, StringComparer.Ordinal))
            .Bind(unlocked => Products.Each(Bindings
                .Map(binding => (binding.Prepare, Values: new ValueSet(toHashMap(binding.Owners.Bind(owner => toSeq(unlocked[owner]))))))
                .Filter(static row => !row.Values.Entries.IsEmpty)
                .Map(static row => row.Prepare(row.Values))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed class ValueSetConverter : JsonConverter<ValueSet> {
    public override ValueSet Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => ValueSet.Keyed([], JsonSerializer.Deserialize(ref reader, ValueSetContext.Default.JsonObject));

    public override void Write(Utf8JsonWriter writer, ValueSet value, JsonSerializerOptions options) => value.Tree.WriteTo(writer, options);
}

internal sealed class ValueDiffConverter : JsonConverter<ValueDiff> {
    public override ValueDiff Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<ValueSet[]>(ref reader, options) is [var before, var after]
            ? before.Diff(after)
            : throw new JsonException($"{nameof(ValueDiff)} holds no values before and after");

    public override void Write(Utf8JsonWriter writer, ValueDiff value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, new[] { value.Before(), value.After() }, options);
}

[JsonSourceGenerationOptions(JsonSerializerDefaults.Strict, WriteIndented = true)]
[JsonSerializable(typeof(ValueSet))]
[JsonSerializable(typeof(JsonObject))]
internal sealed partial class ValueSetContext : JsonSerializerContext;
