using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;

namespace Rasm.Editing.Properties;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class JsonCases {
    private const string Discriminator = "$type";

    extension(JsonSerializerOptions options) {
        public JsonSerializerOptions WithCases()
            => new(options) {
                TypeInfoResolver = (options.TypeInfoResolver ?? new DefaultJsonTypeInfoResolver()).WithAddedModifier(Cased),
                Converters = { new MemberConverter() },
            };
    }

    // --- [CASES]

    private static Seq<(string Identifier, Type Type)> Cases(Type root) {
        Seq<Type> cases = ClosedRecord.Below(root) switch {
            { IsEmpty: true } => toSeq(root.GetNestedTypes(BindingFlags.Public | BindingFlags.NonPublic))
                .Filter(held => held.GetGenericArguments().Length == root.GenericTypeArguments.Length)
                .Map(held => held.IsGenericTypeDefinition ? held.MakeGenericType(root.GenericTypeArguments) : held)
                .Filter(held => held is { IsClass: true, IsSealed: true } && held.IsAssignableTo(root)),
            var below => below.Filter(static held => !held.IsAbstract),
        };
        return cases.Map(static held => held.Name).Distinct().Count == cases.Count
            ? cases.Map(static held => (held.Name, held)).Strict() : cases.Map(static held => (held.FullName ?? held.Name, held)).Strict();
    }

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
                Some: held => fun(() => writer.WriteStringValue(held.Identifier))(),
                None: () => fun(() => Tagged(value, options).WriteTo(writer, options))());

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
