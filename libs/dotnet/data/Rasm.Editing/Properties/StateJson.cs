using System.Collections.Generic;
using System.ComponentModel;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Editing.Values;
using Rasm.Traversals;
using Thinktecture.Text.Json.Serialization;
using UnitsNet.Serialization.SystemTextJson;
using UnitsNet.Serialization.SystemTextJson.Value;

namespace Rasm.Editing.Properties;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StateJson {
    private const string Discriminator = "$type";

    private static readonly ConditionalWeakTable<JsonSerializerOptions, Reads> s_reads = [];

    private sealed record Reads(JsonSerializerOptions Known, JsonSerializerOptions Any);

    private sealed record Row(Seq<string> Path, Seq<Key> Setting, JsonNode? Value) {
        internal Key Key => Property.Keyed(Setting);

        internal Seq<(Row Remaining, Row Bad)> Parts
            => Value is JsonObject held
                ? toSeq(held).Filter(static entry => !Marked(entry.Key)).Map(entry => (
                    this with { Value = new JsonObject(held.Where(other => !string.Equals(other.Key, entry.Key, StringComparison.Ordinal)).Select(Copied)) },
                    new Row(Path.Add(entry.Key), Setting.Add(new Key.Named(entry.Key)), entry.Value))).Strict()
                : [];
    }

    private sealed record Limits<TState>(Property<TState> Setting, TState Start, TState State) : IShapeReader<Fin<Unit>> where TState : notnull {
        public Fin<Unit> Read<T>() where T : notnull
            => Setting is Property<TState, T> setting && setting.Read(State).ToSeq() is [var held] && setting.Read(Start) != Some(held)
                ? setting.Domain(State).Nearest(held).Refusal.Match(Some: static refusal => Fin.Fail<Unit>(refusal), None: static () => Fin.Succ(unit))
                : Fin.Succ(unit);
    }

    private sealed record Laid<TState>(TState Start, JsonNode? Json, TState State, Seq<(Row Row, Error Reason)> Left = default) where TState : notnull {
        internal Laid<TState> Settled(JsonSerializerOptions options, Seq<Row> rows) {
            Laid<TState> reached = Tried(options, rows);
            return reached.Left.IsEmpty || reached.Left.Count == rows.Count ? reached : reached.Settled(options, reached.Left.Map(static row => row.Row).Strict());
        }

        private Laid<TState> Tried(JsonSerializerOptions options, Seq<Row> rows)
            => rows.IsEmpty
                ? this with { Left = [] }
                : Read(options, rows).Match(
                    Succ: static held => held,
                    Fail: error => rows is [var only]
                        ? only.Parts.Choose(part => Read(options, [part.Remaining]).ToOption().Map(held => held with { Left = [Refused(part.Bad, error)] })).Head
                            .IfNone(() => this with { Left = [Refused(only, error)] })
                        : Halved(options, rows.Take(rows.Count / 2).Strict(), rows.Skip(rows.Count / 2).Strict()));

        private Laid<TState> Halved(JsonSerializerOptions options, Seq<Row> first, Seq<Row> second) {
            Laid<TState> begun = Tried(options, first);
            Laid<TState> ended = begun.Tried(options, second);
            return ended with { Left = (begun.Left + ended.Left).Strict() };
        }

        private Fin<Laid<TState>> Read(JsonSerializerOptions options, Seq<Row> rows) {
            JsonNode? json = Over(Json, rows.Map(static row => (row.Path, row.Value)).Strict());
            return from state in Try.lift(() => Optional(json.Deserialize<TState>(options)).ToFin(Fault.Of(EditingReason.Missing, typeof(TState)))).Run()
                   from within in Property.Derived(state).Filter(static setting => setting.Settable).Traverse(setting => setting.Open(new Limits<TState>(setting, Start, state))).As()
                   select this with { Json = json, State = state, Left = [] };
        }

        private static (Row Row, Error Reason) Refused(Row row, Error error)
            => (row, error.IsExceptional ? Fault.Of(EditingReason.Unreadable, row.Key, inner: error) : error);
    }

    extension(JsonSerializerOptions options) {
        [Description("The same options with what a state holds written and read without a converter of the caller's own: cases of a closed record, items of a fixed set, keyed values, quantities, durations and dates, colors and collections of LanguageExt")]
        public JsonSerializerOptions WithCases()
            => new(options) {
                TypeInfoResolver = JsonTypeInfoResolver.Combine(LanguageExtJson.Instance, NodaTimeJson.Instance, options.TypeInfoResolver ?? new DefaultJsonTypeInfoResolver()).WithAddedModifier(Cased),
                IncludeFields = true,
                NumberHandling = options.NumberHandling | JsonNumberHandling.AllowNamedFloatingPointLiterals,
                Converters = {
                    new JsonStringEnumConverter(), new ThinktectureJsonConverterFactory(), new AbbreviatedQuantityConverter(new QuantityValueDecimalNotationConverter()),
                    new UnicolourJson(), new MemberConverter(),
                },
            };

        [Description("A state as JSON, beside the names an earlier read did not know")]
        public JsonNode? Stored<TState>(TState state, JsonObject? unknown = null) where TState : notnull => Beside(JsonSerializer.SerializeToNode(state, options), unknown);

        [Description("Reads a stored state over one to start from. What the file lacks keeps its start, and so does a value that cannot be read or lies outside its limits, with the reason. Names the state does not have come back as unknown")]
        public (TState State, Seq<(Key Setting, Error Reason)> Refused, JsonObject Unknown) Restored<TState>(JsonNode? stored, TState start) where TState : notnull {
            Reads reads = s_reads.GetValue(options, static given => new Reads(Handling(given, JsonUnmappedMemberHandling.Disallow), Handling(given, JsonUnmappedMemberHandling.Skip)));
            JsonNode? from = JsonSerializer.SerializeToNode(start, options);
            Laid<TState> known = new Laid<TState>(start, from, start).Settled(reads.Known, Rows(options, start, from, new Row([], [], stored)));
            Laid<TState> read = known.Settled(reads.Any, known.Left.Map(static row => row.Row).Strict());
            JsonNode? held = known.Left.IsEmpty ? null : JsonSerializer.SerializeToNode(read.State, options);
            Seq<Seq<string>> unknown = known.Left.IsEmpty
                ? []
                : new Laid<TState>(start, held, read.State).Settled(reads.Known, Rows(options, read.State, held, new Row([], [], stored))).Left
                    .Map(static row => row.Row.Path)
                    .Filter(path => !read.Left.Exists(row => path.Take(row.Row.Path.Count) == row.Row.Path)).Strict();
            return (read.State, read.Left.Map(static row => (row.Row.Key, row.Reason)).Strict(), Only(stored, unknown));
        }
    }

    private static JsonSerializerOptions Handling(JsonSerializerOptions options, JsonUnmappedMemberHandling unmapped)
        => options.UnmappedMemberHandling == unmapped ? options : new(options) { UnmappedMemberHandling = unmapped };

    // --- [TREES]

    private static bool Marked(string name) => name.StartsWith('$');

    private static KeyValuePair<string, JsonNode?> Copied(KeyValuePair<string, JsonNode?> entry) => KeyValuePair.Create(entry.Key, entry.Value?.DeepClone());

    private static bool Alike(JsonObject held, JsonObject read)
        => read.Where(static entry => Marked(entry.Key)).All(entry => JsonNode.DeepEquals(held[entry.Key], entry.Value));

    private static Seq<Row> Rows(JsonSerializerOptions options, object? state, JsonNode? json, Row row) {
        JsonTypeInfo? info = state is not null && options.TryGetTypeInfo(state.GetType(), out JsonTypeInfo? known) ? known : null;
        return (json, row.Value) is (JsonObject held, JsonObject read) && info is not { Kind: JsonTypeInfoKind.Dictionary } && Alike(held, read)
            ? toSeq(read).Filter(static entry => !Marked(entry.Key)).Bind(entry => {
                JsonPropertyInfo? member = info?.Properties.FirstOrDefault(property => string.Equals(property.Name, entry.Key, StringComparison.Ordinal));
                string name = member?.AttributeProvider is MemberInfo { Name: var declared } ? declared : entry.Key;
                return Rows(options, state is null ? null : member?.Get?.Invoke(state), held[entry.Key], new Row(row.Path.Add(entry.Key), row.Setting.Add(new Key.Named(name)), entry.Value));
            }).Strict()
            : [row];
    }

    private static JsonNode? Over(JsonNode? held, Seq<(Seq<string> Path, JsonNode? Value)> rows) {
        JsonObject kept = held as JsonObject ?? [];
        return rows switch {
            [] => held?.DeepClone(),
            [{ Path.IsEmpty: true, Value: var value }] => value?.DeepClone(),
            _ => new JsonObject(kept.Select(static entry => entry.Key).Union(rows.Map(static row => row.Path[0]), StringComparer.Ordinal).Select(name => KeyValuePair.Create(name,
                Over(kept[name], rows.Filter(row => string.Equals(row.Path[0], name, StringComparison.Ordinal)).Map(static row => (row.Path.Tail, row.Value)).Strict())))),
        };
    }

    private static JsonNode? Beside(JsonNode? held, JsonNode? unknown)
        => (held, unknown) is (JsonObject kept, JsonObject read) && Alike(kept, read)
            ? new JsonObject(kept.Select(entry => KeyValuePair.Create(entry.Key, Beside(entry.Value, read[entry.Key])))
                .Concat(read.Where(entry => !kept.ContainsKey(entry.Key)).Select(Copied)))
            : held?.DeepClone();

    private static JsonObject Only(JsonNode? stored, Seq<Seq<string>> paths)
        => stored is JsonObject held && !paths.IsEmpty
            ? new JsonObject(held
                .Select(entry => (Entry: entry, Inner: paths.Filter(path => path.IsEmpty || string.Equals(path[0], entry.Key, StringComparison.Ordinal)).Map(static path => path.IsEmpty ? path : path.Tail).Strict()))
                .Where(static row => Marked(row.Entry.Key) || !row.Inner.IsEmpty)
                .Select(static row => row.Entry.Value is JsonObject ? KeyValuePair.Create<string, JsonNode?>(row.Entry.Key, Only(row.Entry.Value, row.Inner)) : Copied(row.Entry)))
            : [];

    // --- [CASES]

    private static Seq<(string Identifier, Type Type)> Cases(Type root)
        => (ClosedRecord.Below(root) switch {
            { IsEmpty: true } => toSeq(root.GetNestedTypes(BindingFlags.Public | BindingFlags.NonPublic))
                .Filter(held => held.GetGenericArguments().Length == root.GenericTypeArguments.Length)
                .Map(held => held.IsGenericTypeDefinition ? held.MakeGenericType(root.GenericTypeArguments) : held)
                .Filter(held => held is { IsClass: true, IsSealed: true } && held.IsAssignableTo(root)),
            var below => below.Filter(static held => !held.IsAbstract),
        }).Map(held => (ClosedRecord.Identifier(root, held), held)).Strict();

    private static void Cased(JsonTypeInfo info) {
        Seq<(string Identifier, Type Type)> cases = info is { Kind: JsonTypeInfoKind.Object, Type: { IsAbstract: true, IsValueType: false }, PolymorphismOptions: null } ? Cases(info.Type) : [];
        _ = cases.Iter(held => (info.PolymorphismOptions ??= new JsonPolymorphismOptions()).DerivedTypes.Add(new JsonDerivedType(held.Type, held.Identifier)));
    }

    // --- [MEMBERS]

    private sealed class MemberConverter : JsonConverterFactory {
        public override bool CanConvert(Type typeToConvert)
            => typeToConvert is { IsClass: true, IsAbstract: true, IsSealed: false, ContainsGenericParameters: false } && !ClosedRecord.Members(typeToConvert).IsEmpty;

        public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
            => (JsonConverter?)Activator.CreateInstance(typeof(MemberConverter<>).MakeGenericType(typeToConvert));
    }

    private sealed class MemberConverter<T> : JsonConverter<T> where T : class {
        private static readonly Seq<(string Name, string Identifier, object Item)> s_members = ClosedRecord.Members(typeof(T));
        private static readonly Seq<(string Identifier, Type Type)> s_cases = Cases(typeof(T));

        public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
            => (JsonNode.Parse(ref reader) switch {
                JsonValue text when text.TryGetValue(out string? member) => s_members.Find(held => string.Equals(held.Identifier, member, StringComparison.Ordinal)).Map(static held => held.Item),
                JsonObject held when held[Discriminator] is JsonValue kind && kind.TryGetValue(out string? identifier) && held.Remove(Discriminator)
                    => s_cases.Find(row => string.Equals(row.Identifier, identifier, StringComparison.Ordinal)).Bind(row => Optional(held.Deserialize(row.Type, options))),
                _ => Option<object>.None,
            }).ValueUnsafe() as T ?? throw new JsonException($"{typeof(T).Name} holds no case or member of that name");

        public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options)
            => s_members.Find(held => held.Item.Equals(value)).Match(
                Some: held => writer.WriteStringValue(held.Identifier),
                None: () => Tagged(value, options).WriteTo(writer, options));

        private static JsonObject Tagged(T value, JsonSerializerOptions options) {
            string identifier = s_cases.Find(held => held.Type == value.GetType()).Map(static held => held.Identifier)
                .IfNone(() => throw new JsonException($"{value.GetType().Name} is no case of {typeof(T).Name}"));
            JsonObject held = JsonSerializer.SerializeToNode(value, value.GetType(), options) as JsonObject
                ?? throw new JsonException($"{identifier} of {typeof(T).Name} holds no members");
            held.Insert(0, Discriminator, identifier);
            return held;
        }
    }
}
