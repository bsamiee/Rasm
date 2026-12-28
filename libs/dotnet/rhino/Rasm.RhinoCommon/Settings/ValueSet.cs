using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EntryKey(string Owner, Seq<string> Path, Option<Guid> Target = default) {
    private const char Separator = '.';

    public static string TypeOwner(Guid type) => type.ToString("D", CultureInfo.InvariantCulture);

    public static string Name(Seq<string> path) => string.Join(Separator, path);

    public static EntryKey Named(string owner, string name) => new(owner, toSeq(name.Split(Separator)));

    internal EntryKey Field => this with { Target = None };

    public bool Includes(EntryKey key) => this == key || (Target.IsNone && this == key.Field);

    internal bool Locked(HashSet<EntryKey> locks) => locks.Contains(this) || (Target.IsSome && locks.Contains(Field));
}

[JsonConverter(typeof(ValueSetConverter))]
public sealed record ValueSet(HashMap<EntryKey, string> Entries) {
    public static ValueSet Of(Seq<ValueSet> parts) => new(parts.Fold(HashMap<EntryKey, string>(), static (held, part) => held + part.Entries));

    public static ValueSet Fields<T>(string owner, T record, Seq<string> prefix = default, Option<Guid> target = default)
        => Keyed(owner.Cons(prefix), JsonSerializer.SerializeToNode(record, RhinoJson.Options), target);

    [Description("The values of an owner laid over its current ones. One that cannot be read or lies outside its limits keeps what it is, with the reason")]
    public Fin<(T State, Seq<(Key Setting, Error Reason)> Refused)> Recalled<T>(string owner, T current, Seq<string> prefix = default, Option<Guid> target = default) where T : notnull
        => toSeq(Entries.AsIterable())
            .Filter(entry => entry.Key.Target == target && string.Equals(entry.Key.Owner, owner, StringComparison.Ordinal) && entry.Key.Path.Take(prefix.Count) == prefix)
            .Map(entry => (entry.Key.Path.Skip(prefix.Count), entry.Value))
            .Strict() switch {
                [] => Fin.Succ<(T State, Seq<(Key Setting, Error Reason)> Refused)>((current, [])),
                var rows => RhinoJson.Decoded(owner, () => RhinoJson.Options.Restored(Merged(JsonSerializer.SerializeToNode(current, RhinoJson.Options), Grown(rows)), current))
                    .Map(static read => (read.State, read.Refused)),
            };

    // --- [TEXT]

    public string Text() => JsonSerializer.Serialize(this, ValueSetContext.Default.ValueSet);

    public static Fin<ValueSet> Read([StringSyntax(StringSyntaxAttribute.Json)] string text)
        => RhinoJson.Decoded(nameof(ValueSet), () => JsonSerializer.Deserialize(text, ValueSetContext.Default.ValueSet));

    // --- [SETS]

    public ValueSet Scoped(Option<IterableNE<EntryKey>> keys) => keys.Match(Some: held => new ValueSet(Entries.Filter((key, _) => held.Any(scope => scope.Includes(key)))), None: () => this);

    public ValueSet Over(ValueSet current, HashSet<EntryKey> locks) => new(Addressed(current.Targets, locks) + current.Entries);

    internal Seq<(string Owner, Option<Guid> Target)> Targets => toSeq(Entries.Keys.Select(static key => (key.Owner, key.Target)).Distinct());

    internal HashMap<EntryKey, string> Addressed(Seq<(string Owner, Option<Guid> Target)> targets, HashSet<EntryKey> locks) {
        ILookup<string, Option<Guid>> byOwner = targets.ToLookup(static row => row.Owner, static row => row.Target, StringComparer.Ordinal);
        HashMap<EntryKey, string> shared = toHashMap(Entries.AsIterable().Where(static entry => entry.Key.Target.IsNone)
            .SelectMany(entry => byOwner[entry.Key.Owner].DefaultIfEmpty().Select(id => (entry.Key with { Target = id }, entry.Value))));
        return (Entries.Filter(static (key, _) => key.Target.IsSome) + shared).Filter((key, _) => !key.Locked(locks));
    }

    public Fin<ValueSet> Shared() {
        FrozenDictionary<string, int> counts = Targets.CountBy(static row => row.Owner, StringComparer.Ordinal).ToFrozenDictionary(StringComparer.Ordinal);
        return toSeq(Entries.AsIterable().GroupBy(static entry => entry.Key.Field, static entry => entry.Value))
            .Traverse(group => toSeq(group).Strict() switch {
                [var first, ..] values when values.Count == counts[group.Key.Owner] && values.ForAll(value => StringComparer.Ordinal.Equals(value, first))
                    => Fin.Succ((group.Key, first)),
                _ => Fault.Of(RhinoReason.Mismatched, group.Key),
            }).As()
            .Map(static rows => new ValueSet(toHashMap(rows)));
    }

    public ValueDiff Preview(ValueSet captured, HashSet<EntryKey> locks) => captured.Diff(new ValueSet(Common(captured, locks) + captured.Entries));

    public bool Matches(ValueSet captured, HashSet<EntryKey> locks) => Common(captured, locks) is { IsEmpty: false } shared && shared == captured.Entries.Intersect(shared.Keys);

    private HashMap<EntryKey, string> Common(ValueSet captured, HashSet<EntryKey> locks) => Addressed(captured.Targets, locks).Intersect(captured.Entries.Keys);

    public ValueDiff Diff(ValueSet after)
        => new(Entries.Union<string, Change<string>>(after.Entries,
                static (_, held) => Change<string>.Removed(held),
                static (_, recalled) => Change<string>.Added(recalled),
                static (_, held, recalled) => ValueDiff.Between(held, recalled))
            .Filter(static change => change.HasChanged));

    // --- [TREES]

    internal JsonNode Tree
        => toSeq(Entries.AsIterable().GroupBy(static entry => entry.Key.Target)
                .OrderBy(static group => group.Key.IsSome)
                .ThenBy(static group => group.Key.IfNone(Guid.Empty)))
            .Map(static group => (Target: group.Key, Fields: Branch(toSeq(group).Map(static entry => (entry.Key.Owner.Cons(entry.Key.Path), entry.Value)))))
            .Strict() switch {
                [] => new JsonObject(),
                [{ Target.IsNone: true, Fields: var fields }] => fields,
                var groups => new JsonArray([.. groups.Map(static row => new JsonArray(JsonValue.Create(row.Target.ToNullable()), row.Fields))]),
            };

    internal static ValueSet Keyed(Seq<string> path, JsonNode? node, Option<Guid> target = default)
        => path.IsEmpty && node is not JsonObject
            ? throw new JsonException(nameof(ValueSet))
            : new(toHashMap(Leaves(node, path).Map(leaf => (new EntryKey(leaf.Path[0], leaf.Path.Tail, target), leaf.Text))));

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

    public ValueDiff Then(ValueDiff later) => new(Changes.Union(later.Changes, static (_, earlier, next) => Between(Prior(earlier), next.ToOption())).Filter(static change => change.HasChanged));

    public static ValueDiff Together(Seq<ValueDiff> diffs) => new(diffs.Fold(Unchanged.Changes, static (earlier, later) => earlier + later.Changes));

    internal static Change<string> Between(string before, string after) => string.Equals(before, after, StringComparison.Ordinal) ? Change<string>.None : Change<string>.Mapped(before, after);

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

    private ValueSet Recalled(Func<Change<string>, Option<string>> text) => new(toHashMap(toSeq(Changes.AsIterable()).Choose(entry => text(entry.Value).Map(held => (entry.Key, held)))));
}

public sealed record ValueBinding : Monoid<ValueBinding> {
    internal sealed record Part(string Owner, Guid Target, ValueSet Defaults, IO<(ValueSet Current, Func<ValueSet, Fin<(ValueDiff Diff, IO<IO<Unit>> Swap)>> Prepare)> Read);

    private Seq<Part> Parts { get; init; }

    public static ValueBinding Empty { get; } = new();

    public ValueBinding Combine(ValueBinding rhs) => new() { Parts = Parts + rhs.Parts };

    public static ValueBinding operator +(ValueBinding left, ValueBinding right) => left.Combine(right);

    public static ValueBinding Of<T>(string owner, Guid target, T @default, StateSource<T> state) where T : notnull
        => new() {
            Parts = Seq(new Part(owner, target, ValueSet.Fields(owner, @default, target: target),
            from rows in state.Read
            from prior in IO.lift(rows switch {
                [var only] => Fin.Succ(only),
                [] => Fault.Of(RhinoReason.Missing, (owner, target)),
                _ => Fault.Of(RhinoReason.Mismatched, (owner, target)),
            })
            let current = ValueSet.Fields(owner, prior, target: target)
            let replace = fun((T expected, ValueSet expectedSet, T replacement) => state.Write(new Commit<T>(owner, held =>
                Same(owner, target, held, expected, expectedSet) ? replacement : Fault.Of(RhinoReason.Mismatched, (owner, target)))))
            select (current, fun((ValueSet incoming) =>
                from read in incoming.Recalled(owner, prior, target: target)
                from whole in read.Refused.IsEmpty ? Fin.Succ(unit) : Fault.Of(RhinoReason.Unreadable, (owner, target), inner: Error.Many(read.Refused.Map(static row => row.Reason)))
                let next = read.State
                let after = ValueSet.Fields(owner, next, target: target)
                let diff = current.Diff(after)
                let restore = state.Read.Bind(values => values switch {
                    [var held] when Same(owner, target, held, prior, current) => unitIO,
                    [_] => replace(next, after, prior),
                    _ => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, (owner, target))),
                })
                select (diff, diff.Changes.IsEmpty ? IO.pure(unitIO) : Preference.Exchange(replace(prior, current, next), restore))))))
        };

    private static bool Same<T>(string owner, Guid target, T held, T expected, ValueSet expectedSet) => Preference.Same(held, expected) || ValueSet.Fields(owner, held, target: target) == expectedSet;

    // --- [VALUES]

    public ValueSet Defaults => ValueSet.Of(Parts.Map(static part => part.Defaults));

    internal IO<Seq<Part>> Targets => IO.lift(Conversions.Unique(Parts, static part => (part.Owner, part.Target)));

    public IO<ValueSet> Capture => Targets.Bind(static bindings => Calls.Each(bindings.Map(static binding => binding.Read.Map(static read => read.Current)))).Map(ValueSet.Of);

    public IO<ValueDiff> Apply(ValueSet incoming, HashSet<EntryKey> locks) => Swap(incoming, locks).Map(static applied => applied.Diff);

    internal IO<(ValueDiff Diff, IO<Unit> Restore)> Swap(ValueSet incoming, HashSet<EntryKey> locks)
        => from bindings in Targets
           let fields = incoming.Addressed(bindings.Map(static binding => (binding.Owner, Some(binding.Target))), locks)
           let owners = toHashSet(bindings.Map(static binding => (binding.Owner, binding.Target)))
           let missing = toSeq(fields.Keys.Where(key => key.Target.Exists(id => !owners.Contains((key.Owner, id))))).Strict()
           from found in IO.lift(Fault.Unless(missing.IsEmpty, RhinoReason.Missing, missing))
           let byTarget = fields.AsIterable().ToLookup(static row => (row.Key.Owner, row.Key.Target), static row => (row.Key, row.Value))
           from edits in Calls.Each(from binding in bindings
                                    let address = (binding.Owner, Some(binding.Target))
                                    where byTarget.Contains(address)
                                    select binding.Read.Bind(read => IO.lift(read.Prepare(new ValueSet(toHashMap(byTarget[address]))))))
           let diff = ValueDiff.Together(edits.Map(static edit => edit.Diff))
           from restore in Preference.Swap(edits.Map(static edit => edit.Swap))
           select (diff, restore);
}

internal sealed class ValueSetConverter : JsonConverter<ValueSet> {
    public override ValueSet Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonNode.Parse(ref reader) switch {
            JsonArray groups => ValueSet.Of(toSeq(groups).Map(static group => group switch {
                JsonArray and [null, JsonObject fields] => ValueSet.Keyed([], fields),
                JsonArray and [JsonValue id, JsonObject fields] when id.TryGetValue(out Guid target) => ValueSet.Keyed([], fields, target),
                _ => throw new JsonException(nameof(EntryKey.Target)),
            })),
            var fields => ValueSet.Keyed([], fields),
        };

    public override void Write(Utf8JsonWriter writer, ValueSet value, JsonSerializerOptions options) => value.Tree.WriteTo(writer, options);
}

internal sealed class ValueDiffConverter : JsonConverter<ValueDiff> {
    public override ValueDiff Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<ValueSet[]>(ref reader, options) is [{ } before, { } after]
            ? before.Diff(after)
            : throw new JsonException($"{nameof(ValueDiff)} holds no values before and after");

    public override void Write(Utf8JsonWriter writer, ValueDiff value, JsonSerializerOptions options) => JsonSerializer.Serialize(writer, new[] { value.Before(), value.After() }, options);
}

[JsonSourceGenerationOptions(JsonSerializerDefaults.Strict, WriteIndented = true)]
[JsonSerializable(typeof(ValueSet))]
internal sealed partial class ValueSetContext : JsonSerializerContext;
