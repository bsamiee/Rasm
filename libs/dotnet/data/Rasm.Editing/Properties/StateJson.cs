using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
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
    private const string AfterLast = "-";

    private static readonly ConditionalWeakTable<JsonSerializerOptions, JsonSerializerOptions> s_lenient = [];
    private static readonly Func<Type, Seq<(string Identifier, Type Type)>> s_cases = memoUnsafe<Type, Seq<(string Identifier, Type Type)>>(static root => (ClosedRecord.Below(root) switch {
        { IsEmpty: true } => toSeq(root.GetNestedTypes(BindingFlags.Public | BindingFlags.NonPublic))
            .Filter(held => held.GetGenericArguments().Length == root.GenericTypeArguments.Length)
            .Map(held => held.IsGenericTypeDefinition ? held.MakeGenericType(root.GenericTypeArguments) : held)
            .Filter(held => held is { IsClass: true, IsSealed: true } && held.IsAssignableTo(root)),
        var below => below.Filter(static held => !held.IsAbstract),
    }).Map(held => (ClosedRecord.Identifier(root, held), held)).Strict());

    private sealed record Row(Seq<string> Path, Seq<Key> Setting, JsonNode? Value, Type? Type) {
        internal bool Known { get; init; } = true;
        internal bool Needed { get; init; }
        internal Key Key => Property.Keyed(Setting);
    }

    private sealed record Limits<TState>(Property<TState> Setting, TState Start, TState State) : IShapeReader<Fin<Unit>> where TState : notnull {
        public Fin<Unit> Read<T>() where T : notnull
            => Setting is Property<TState, T> setting && setting.Read(State).ToSeq() is [var held] && setting.Read(Start) != Some(held)
                ? setting.Domain(State).Nearest(held).Refusal.Match<Fin<Unit>>(Some: static refusal => refusal, None: static () => unit)
                : unit;
    }

    private sealed record Laid<TState>(TState Start, JsonNode? Json, TState State, Seq<(Row Row, Error Reason)> Left = default) where TState : notnull {
        internal Laid<TState> Settled(JsonSerializerOptions options, Seq<Row> rows) {
            Laid<TState> reached = Tried(options, rows);
            return reached.Left.IsEmpty || reached.Left.Count == rows.Count ? reached : reached.Settled(options, reached.Left.Map(static row => row.Row).Strict());
        }

        private Laid<TState> Tried(JsonSerializerOptions options, Seq<Row> rows)
            => rows.IsEmpty
                ? this with { Left = [] }
                : Read(options, rows).IfFail(error => rows is [var only]
                    ? Reduced(options, only, error)
                    : Halved(options, rows.Take(rows.Count / 2).Strict(), rows.Skip(rows.Count / 2).Strict()));

        [Description("What can be read of a value, where it can be made without the rest")]
        private Laid<TState> Reduced(JsonSerializerOptions options, Row row, Error error) {
            (JsonNode? core, Seq<Row> rest) = Parts(options, row);
            return (rest.IsEmpty ? None : Read(options, [row with { Value = core }]).ToOption()).Map(held => held.Settled(options, rest))
                .IfNone(() => this with { Left = [(row, error.IsExceptional ? Fault.Of(EditingReason.Unreadable, row.Key, inner: error) : error)] });
        }

        private Laid<TState> Halved(JsonSerializerOptions options, Seq<Row> first, Seq<Row> second) {
            Laid<TState> begun = Tried(options, first);
            Laid<TState> ended = begun.Tried(options, second);
            return ended with { Left = (begun.Left + ended.Left).Strict() };
        }

        private Fin<Laid<TState>> Read(JsonSerializerOptions options, Seq<Row> rows) {
            JsonNode? json = Over(Json, rows.Map(static row => (row.Path, row.Value)).Strict());
            return from state in Deserialized<TState>(options, json)
                   from within in Property.Derived(state).Filter(static setting => setting.Settable).Traverse(setting => setting.Open(new Limits<TState>(setting, Start, state))).As()
                   select this with { Json = json, State = state, Left = [] };
        }
    }

    extension(JsonSerializerOptions options) {
        [Description("The same options with what a state holds written and read without a converter of the caller's own: cases of a closed record, items of a fixed set, keyed values, quantities, durations and dates, colors, published colour maps and collections of LanguageExt")]
        public JsonSerializerOptions WithCases()
            => new(options) {
                TypeInfoResolver = JsonTypeInfoResolver.Combine(LanguageExtJson.Instance, NodaTimeJson.Instance, options.TypeInfoResolver ?? new DefaultJsonTypeInfoResolver()).WithAddedModifier(Cased),
                IncludeFields = true,
                NumberHandling = options.NumberHandling | JsonNumberHandling.AllowNamedFloatingPointLiterals,
                Converters = {
                    new JsonStringEnumConverter(), new ThinktectureJsonConverterFactory(), new AbbreviatedQuantityConverter(new QuantityValueDecimalNotationConverter()),
                    new UnicolourJson(), new ColourmapJson(), new MemberConverter(),
                },
            };

        [Description("A state as JSON. Names of another version in the JSON it takes the place of stay beside the same case, and in a list with the item that holds them")]
        public JsonNode? Stored<TState>(TState state, Option<JsonNode> prior = default) where TState : notnull {
            JsonNode? held = JsonSerializer.SerializeToNode(state, options);
            return prior.Match<JsonNode?>(Some: stored => Beside(options, held, new Row([], [], stored, typeof(TState))), None: () => held);
        }

        [Description("Reads a stored state over one to start from. What the file lacks keeps its start, and so does a value that cannot be read or lies outside its limits, with the reason. Names the state does not have are unknown")]
        public (TState State, Seq<(Key Setting, Error Reason)> Refused, Seq<Key> Unknown) Restored<TState>(JsonNode? stored, TState start) where TState : notnull {
            JsonNode? from = JsonSerializer.SerializeToNode(start, options);
            Row whole = new([], [], stored, typeof(TState));
            Laid<TState> read = new Laid<TState>(start, from, start).Settled(Lenient(options), Rows(options, from, whole));
            return (read.State, read.Left.Map(static row => (row.Row.Key, row.Reason)).Strict(), Unknown(options, whole));
        }

        [Description("Reads a stored state with none to start from. A value that cannot be read is left out where the state can be made without it, with the reason")]
        public Fin<(TState State, Seq<(Key Setting, Error Reason)> Refused, Seq<Key> Unknown)> Restored<TState>(JsonNode? stored) where TState : notnull
            => Deserialized<TState>(Lenient(options), stored)
                .BindFail(error => Deserialized<TState>(Lenient(options), Parts(Lenient(options), new Row([], [], stored, typeof(TState))).Core).MapFail(_ => error))
                .Map(start => options.Restored(stored, start));
    }

    private static JsonSerializerOptions Lenient(JsonSerializerOptions options)
        => options.UnmappedMemberHandling is JsonUnmappedMemberHandling.Skip ? options
            : s_lenient.GetValue(options, static held => new(held) { UnmappedMemberHandling = JsonUnmappedMemberHandling.Skip });

    private static Fin<TState> Deserialized<TState>(JsonSerializerOptions options, JsonNode? json) where TState : notnull
        => Try.lift(() => Optional(json.Deserialize<TState>(options)).ToFin(Fault.Of(EditingReason.Missing, typeof(TState)))).Run();

    // --- [TREES]

    private static bool Marked(string name) => name.StartsWith('$');

    private static bool Alike(JsonObject held, JsonObject read)
        => read.Where(static entry => Marked(entry.Key)).All(entry => JsonNode.DeepEquals(held[entry.Key], entry.Value));

    private static Seq<Row> Rows(JsonSerializerOptions options, JsonNode? from, Row row)
        => (from, row.Value) is (JsonObject held, JsonObject read) && Alike(held, read) && Contract(options, row.Type, read) is { Kind: JsonTypeInfoKind.Object }
            ? Children(options, row).Bind(child => Rows(options, held[child.Path[^1]], child)).Strict()
            : [row];

    private static JsonNode? Over(JsonNode? held, Seq<(Seq<string> Path, JsonNode? Value)> rows) {
        JsonObject kept = held as JsonObject ?? [];
        return rows switch {
            [] => held?.DeepClone(),
            [{ Path.IsEmpty: true, Value: var value }] => value?.DeepClone(),
            _ when held is JsonArray items => new JsonArray([.. items.Select((item, index) => Over(item, Under(Placed(index)))), .. Under(AfterLast).Map(static row => row.Value?.DeepClone())]),
            _ => new JsonObject(kept.Select(static entry => entry.Key).Union(rows.Map(static row => row.Path[0]), StringComparer.Ordinal).Select(name => KeyValuePair.Create(name, Over(kept[name], Under(name))))),
        };

        Seq<(Seq<string> Path, JsonNode? Value)> Under(string name) => rows.Filter(row => string.Equals(row.Path[0], name, StringComparison.Ordinal)).Map(static row => (row.Path.Tail, row.Value)).Strict();
    }

    private static string Placed(int index) => string.Create(CultureInfo.InvariantCulture, $"{index}");

    [Description("The least a value can be made from, and what can be left out of it. An item of a list that cannot be made is left out whole, unless none can")]
    private static (JsonNode? Core, Seq<Row> Remaining) Parts(JsonSerializerOptions options, Row row) {
        return (row.Value, Contract(options, row.Type, row.Value)) switch {
            (JsonObject held, { Kind: JsonTypeInfoKind.Object or JsonTypeInfoKind.Dictionary }) => Divided(held),
            (JsonArray, { Kind: JsonTypeInfoKind.Enumerable }) => Listed(Children(options, row).Map(item => (Item: item, Made: Made(item))).Strict()),
            _ => (row.Value, []),
        };

        Option<(JsonNode? Core, Seq<Row> Remaining)> Made(Row item)
            => Some((Core: item.Value, Remaining: Seq<Row>())).Filter(whole => Reads(whole.Core, item.Type)) || Some(Parts(options, item)).Filter(least => Reads(least.Core, item.Type));

        bool Reads(JsonNode? json, Type? type) => type is not null && Try.lift(() => Optional(json.Deserialize(type, options))).Run().IsSucc;

        (JsonNode? Core, Seq<Row> Remaining) Listed(Seq<(Row Item, Option<(JsonNode? Core, Seq<Row> Remaining)> Made)> items) {
            Seq<(JsonNode? Core, Seq<Row> Remaining)> kept = items.Choose(static item => item.Made).Strict();
            return kept.IsEmpty ? (row.Value, []) : (new JsonArray([.. kept.Map(static made => made.Core?.DeepClone())]), (
                kept.Map((made, index) => made.Remaining.Map(rest => rest with { Path = row.Path.Add(Placed(index)) + rest.Path.Skip(row.Path.Count + 1) })).Flatten()
                + items.Filter(static item => item.Made.IsNone).Map(item => item.Item with { Path = row.Path.Add(AfterLast) })).Strict());
        }

        (JsonNode? Core, Seq<Row> Remaining) Divided(JsonObject held) {
            (Seq<Row> needed, Seq<Row> rest) = Children(options, row).Partition(static child => child.Needed);
            Seq<(string Name, JsonNode? Core, Seq<Row> Remaining)> kept = needed.Map(child => {
                (JsonNode? core, Seq<Row> further) = Parts(options, child);
                return (child.Path[^1], core, further);
            }).Strict();
            return (new JsonObject(held.Where(static entry => Marked(entry.Key)).Select(static entry => (Name: entry.Key, Core: entry.Value))
                    .Concat(kept.Map(static child => (child.Name, child.Core))).Select(static part => KeyValuePair.Create(part.Name, part.Core?.DeepClone()))),
                (kept.Bind(static child => child.Remaining) + rest).Strict());
        }
    }

    // --- [VERSIONS]

    private static Seq<Key> Unknown(JsonSerializerOptions options, Row row)
        => row.Value is JsonArray items && items.All(static item => item is null or JsonValue) ? []
            : Children(options, row).Bind(child => child.Known ? Unknown(options, child) : Seq(child.Key)).Strict();

    private static JsonNode? Beside(JsonSerializerOptions options, JsonNode? held, Row prior) {
        return (held, prior.Value) switch {
            _ when Unknown(options, prior).IsEmpty => held?.DeepClone(),
            (JsonObject kept, JsonObject read) when Alike(kept, read) => Joined(kept, Children(options, prior).Strict()),
            (JsonArray kept, JsonArray read) => Listed(kept, read.Count, Children(options, prior).Map(static (row, index) => (Row: row, Index: index))
                .Filter(item => !Unknown(options, item.Row).IsEmpty).Strict()),
            _ => held?.DeepClone(),
        };

        JsonObject Joined(JsonObject kept, Seq<Row> rows) {
            HashMap<string, Row> known = toHashMap(rows.Filter(static row => row.Known).Map(static row => (row.Path[^1], row)));
            return new(kept.Select(entry => KeyValuePair.Create(entry.Key, known.Find(entry.Key).Match(Some: row => Beside(options, entry.Value, row), None: () => entry.Value?.DeepClone())))
                .Concat(rows.Filter(row => !row.Known && !kept.ContainsKey(row.Path[^1])).Map(static row => KeyValuePair.Create(row.Path[^1], row.Value?.DeepClone()))));
        }

        JsonArray Listed(JsonArray kept, int count, Seq<(Row Row, int Index)> rows) {
            (HashMap<int, Row> same, Seq<(Row Row, int Index)> edited) = rows.Fold((Same: HashMap<int, Row>(), Edited: Seq<(Row Row, int Index)>()), (state, item) =>
                toSeq(Range(0, kept.Count)).Find(at => !state.Same.ContainsKey(at) && JsonNode.DeepEquals(Beside(options, kept[at], item.Row), item.Row.Value)).Match(
                    Some: at => (state.Same.Add(at, item.Row), state.Edited),
                    None: () => (state.Same, state.Edited.Add(item))));
            HashMap<int, Row> placed = edited.Filter(item => kept.Count == count && !same.ContainsKey(item.Index)).Fold(same, static (held, item) => held.Add(item.Index, item.Row));
            return new([.. kept.Select((item, index) => placed.Find(index).Match(Some: row => Beside(options, item, row), None: () => item?.DeepClone()))]);
        }
    }

    // --- [CONTRACTS]

    [Description("What stands directly in a value. A name its contract lacks is of another version, and what its constructor asks for is needed to make it")]
    private static Seq<Row> Children(JsonSerializerOptions options, Row row) {
        return (row.Value, Contract(options, row.Type, row.Value)) switch {
            (JsonObject held, { Kind: JsonTypeInfoKind.Object } info) => Entries(held).Map(entry => Stated(entry, info, info.Properties.FirstOrDefault(property => string.Equals(property.Name, entry.Key,
                options.PropertyNameCaseInsensitive ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal)))),
            (JsonObject held, { Kind: JsonTypeInfoKind.Dictionary, ElementType: var element }) => Entries(held).Map(entry => Held(entry.Key, new Key.Named(entry.Key), entry.Value, element)),
            (JsonArray held, { Kind: JsonTypeInfoKind.Enumerable, ElementType: var element }) => toSeq(held).Map((item, index) => Held(Placed(index), new Key.Position((uint)index), item, element)),
            _ => [],
        };

        static Seq<KeyValuePair<string, JsonNode?>> Entries(JsonObject held) => toSeq(held).Filter(static entry => !Marked(entry.Key));

        Row Held(string name, Key setting, JsonNode? value, Type? type) => new(row.Path.Add(name), row.Setting.Add(setting), value, type);

        Row Stated(KeyValuePair<string, JsonNode?> entry, JsonTypeInfo info, JsonPropertyInfo? member)
            => Held(member?.Name ?? entry.Key, new Key.Named(member?.AttributeProvider is MemberInfo { Name: var declared } ? declared : entry.Key), entry.Value, member?.PropertyType) with {
                Known = member is not null || info.Properties.Any(static property => property.IsExtensionData),
                Needed = member is { IsRequired: true } || member?.AssociatedParameter is { HasDefaultValue: false } parameter
                    && (options.RespectRequiredConstructorParameters || parameter is { IsNullable: false, ParameterType.IsValueType: false }),
            };
    }

    [Description("How a value is written: as its case where it states one, and as what an Option holds")]
    private static JsonTypeInfo? Contract(JsonSerializerOptions options, Type? type, JsonNode? json) {
        return type switch {
            null => null,
            { IsConstructedGenericType: true, GenericTypeArguments: [var inner] } when type.GetGenericTypeDefinition() == typeof(Option<>) || type.GetGenericTypeDefinition() == typeof(Nullable<>)
                => Contract(options, inner, json),
            _ => options.TryGetTypeInfo(type, out JsonTypeInfo? info) ? Stated(info) : null,
        };

        JsonTypeInfo? Stated(JsonTypeInfo info)
            => (json as JsonObject)?[Discriminator] is JsonValue kind && kind.TryGetValue(out string? identifier)
                ? (info.PolymorphismOptions is { DerivedTypes: var derived }
                        ? toSeq(derived).Choose(static held => held.TypeDiscriminator is string name ? Some((Identifier: name, Type: held.DerivedType)) : None)
                        : s_cases(info.Type))
                    .Find(held => string.Equals(held.Identifier, identifier, StringComparison.Ordinal))
                    .Match(Some: held => Contract(options, held.Type, json: null), None: () => info)
                : info;
    }

    // --- [CASES]

    private static void Cased(JsonTypeInfo info) {
        Seq<(string Identifier, Type Type)> cases = info is { Kind: JsonTypeInfoKind.Object, Type: { IsAbstract: true, IsValueType: false }, PolymorphismOptions: null } ? s_cases(info.Type) : [];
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

        public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
            => (JsonNode.Parse(ref reader) switch {
                JsonValue text when text.TryGetValue(out string? member) => s_members.Find(held => string.Equals(held.Identifier, member, StringComparison.Ordinal)).Map(static held => held.Item),
                JsonObject held when held[Discriminator] is JsonValue kind && kind.TryGetValue(out string? identifier) && held.Remove(Discriminator)
                    => s_cases(typeof(T)).Find(row => string.Equals(row.Identifier, identifier, StringComparison.Ordinal)).Bind(row => Optional(held.Deserialize(row.Type, options))),
                _ => Option<object>.None,
            }).ValueUnsafe() as T ?? throw new JsonException($"{typeof(T).Name} holds no case or member of that name");

        public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options)
            => s_members.Find(held => held.Item.Equals(value)).Match(
                Some: held => writer.WriteStringValue(held.Identifier),
                None: () => Tagged(value, options).WriteTo(writer, options));

        private static JsonObject Tagged(T value, JsonSerializerOptions options) {
            string identifier = s_cases(typeof(T)).Find(held => held.Type == value.GetType()).Map(static held => held.Identifier)
                .IfNone(() => throw new JsonException($"{value.GetType().Name} is no case of {typeof(T).Name}"));
            JsonObject held = JsonSerializer.SerializeToNode(value, value.GetType(), options) as JsonObject
                ?? throw new JsonException($"{identifier} of {typeof(T).Name} holds no members");
            held.Insert(0, Discriminator, identifier);
            return held;
        }
    }
}
