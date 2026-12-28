using System.Collections.Generic;
using System.ComponentModel;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;

namespace Rasm.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record Writing<TState>(Property<TState> Setting, TState State, JsonSerializerOptions Options) : IShapeReader<KeyValuePair<string, JsonNode?>> where TState : notnull {
    public KeyValuePair<string, JsonNode?> Read<T>() where T : notnull
        => new(Setting.Key.Identifier, Setting is Property<TState, T> setting && setting.Read(State).ToSeq() is [var held] ? JsonSerializer.SerializeToNode(held, Options) : null);
}

file sealed record Reading<TState>(Property<TState> Setting, TState State, JsonNode? Stored, JsonSerializerOptions Options) : IShapeReader<Fin<TState>> where TState : notnull {
    public Fin<TState> Read<T>() where T : notnull
        => from setting in Setting is Property<TState, T> typed ? Fin.Succ(typed) : Fault.Of(EditingReason.Unfit, Setting.Key)
           from held in Try.lift(() => Optional(Stored.Deserialize<T>(Options)).ToFin(Fault.Of(EditingReason.Missing, Setting.Key))).Run()
               .MapFail(error => Fault.Of(EditingReason.Unreadable, Setting.Key, inner: error))
           from written in setting.Written(State, held)
           select written;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StateJson {
    private const string Discriminator = "$type";

    extension(JsonSerializerOptions options) {
        public JsonSerializerOptions WithCases()
            => new(options) {
                TypeInfoResolver = (options.TypeInfoResolver ?? new DefaultJsonTypeInfoResolver()).WithAddedModifier(Cased),
                Converters = { new MemberConverter() },
            };

        [Description("Every setting of a state under its key, beside the ones an earlier read did not know. The options say how one value is written, so they hold a converter for each kind that JSON lacks, as Option and Seq")]
        public JsonObject Stored<TState>(TState state, JsonObject? unknown = null) where TState : notnull {
            Seq<Property<TState>> settings = Settings(state);
            return new([.. settings.Map(setting => setting.Open(new Writing<TState>(setting, state, options))), .. Unknown(settings, unknown ?? new JsonObject())]);
        }

        [Description("Reads stored settings over a state to start from. A setting the file lacks keeps its start, and so does one that cannot be read or lies outside its limits, with the reason. Names no setting has come back as unknown")]
        public (TState State, Seq<(Key Setting, Error Reason)> Refused, JsonObject Unknown) Restored<TState>(JsonObject stored, TState start) where TState : notnull {
            Seq<Property<TState>> settings = Settings(start);
            (TState state, Seq<(Property<TState> Setting, Error Reason)> refused) = Settled(start, settings.Filter(setting => stored.ContainsKey(setting.Key.Identifier)).Strict());
            return (state, refused.Map(static row => (row.Setting.Key, row.Reason)).Strict(), new(Unknown(settings, stored)));

            (TState, Seq<(Property<TState> Setting, Error Reason)>) Settled(TState from, Seq<Property<TState>> pending) {
                (TState reached, Seq<(Property<TState> Setting, Error Reason)> left) = pending.Fold((State: from, Left: Seq<(Property<TState> Setting, Error Reason)>()), (held, setting) =>
                    setting.Open(new Reading<TState>(setting, held.State, stored[setting.Key.Identifier], options)).Match(
                        Succ: next => (next, held.Left),
                        Fail: reason => (held.State, held.Left.Add((setting, reason)))));
                return left.IsEmpty || left.Count == pending.Count ? (reached, left) : Settled(reached, left.Map(static row => row.Setting).Strict());
            }
        }
    }

    private static Seq<Property<TState>> Settings<TState>(TState state) where TState : notnull => Property.Derived(state).Filter(static property => property.Settable).Strict();

    private static Seq<KeyValuePair<string, JsonNode?>> Unknown<TState>(Seq<Property<TState>> settings, JsonObject stored) where TState : notnull
        => toSeq(stored).Filter(entry => !settings.Exists(setting => string.Equals(setting.Key.Identifier, entry.Key, StringComparison.Ordinal)))
            .Map(static entry => KeyValuePair.Create(entry.Key, entry.Value?.DeepClone())).Strict();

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
