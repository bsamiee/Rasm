using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using NodaTime.Serialization.SystemTextJson;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.Runtime;
using UnitsNet.Serialization.SystemTextJson;
using UnitsNet.Serialization.SystemTextJson.Value;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Persistence;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DictionaryOwner(IO<ArchivableDictionary> Read, Func<Func<ArchivableDictionary, Fin<Unit>>, IO<Unit>> Edit) {
    public static DictionaryOwner Of<TOwner>(IO<TOwner> acquire, Option<Func<TOwner, IO<Unit>>> commit = default) where TOwner : CommonObject
        => new(
            acquire.Map(ArchivableDictionaries.Held),
            edit =>
                from owner in acquire
                from edited in IO.lift(edit(owner.UserDictionary))
                from committed in commit.Traverse(write => write(owner)).As()
                select edited);
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record StoredRecord<T> {
    public Option<T> Present => Switch(decoded: static decoded => Some(decoded.Value), absent: static _ => Option<T>.None, newer: static _ => Option<T>.None);

    public sealed record Decoded(T Value) : StoredRecord<T>;
    public sealed record Absent : StoredRecord<T>;
    public sealed record Newer(ArchivableDictionary Raw) : StoredRecord<T>;
}

public sealed record DictionaryCodec<T>(string Name, int Version, Func<T, Fin<ArchivableDictionary>> Encode, Func<ArchivableDictionary, Fin<T>> Decode) {
    public Fin<ArchivableDictionary> ToDictionary(T value)
        => Encode(value).Map(encoded => {
            (encoded.Name, encoded.Version) = (Name, Version);
            return encoded;
        });

    internal Fin<Option<ArchivableDictionary>> ToDictionary(StoredRecord<T> record)
        => record.Switch(
            this,
            decoded: static (codec, decoded) => codec.ToDictionary(decoded.Value).Map(Some),
            absent: static (_, _) => Option<ArchivableDictionary>.None,
            newer: static (_, newer) => Some(newer.Raw));

    public Fin<StoredRecord<T>> FromDictionary(ArchivableDictionary stored)
        => stored.Version.CompareTo(Version) switch {
            0 => Decode(stored).Map(static StoredRecord<T> (value) => new StoredRecord<T>.Decoded(value)),
            > 0 => new StoredRecord<T>.Newer(stored),
            _ => new StoredRecord<T>.Absent(),
        };

    public Error Refusal(ArchivableDictionary stored)
        => Fault.Of(RhinoReason.Unreadable, (Name, Stored: stored.Version, Current: Version));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class TypeConverterJson<T> : JsonConverter<T> {
    private static readonly TypeConverter s_converter = TypeDescriptor.GetConverter(typeof(T));

    public override T? Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.GetString() is { } text ? (T?)s_converter.ConvertFromInvariantString(text) : default;

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options)
        => writer.WriteStringValue(s_converter.ConvertToInvariantString(value));
}

internal sealed class LanguageExtConverterFactory : JsonConverterFactory {
    private static readonly FrozenDictionary<Type, Type> s_converters = new Dictionary<Type, Type> {
        [typeof(Option<>)] = typeof(OptionJson<>),
        [typeof(Lst<>)] = typeof(LstJson<>),
        [typeof(HashMap<,>)] = typeof(HashMapJson<,>),
    }.ToFrozenDictionary();

    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsGenericType && s_converters.ContainsKey(typeToConvert.GetGenericTypeDefinition());

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
        => (JsonConverter?)Activator.CreateInstance(s_converters[typeToConvert.GetGenericTypeDefinition()].MakeGenericType(typeToConvert.GetGenericArguments()));
}

internal sealed class OptionJson<T> : JsonConverter<Option<T>> {
    public override Option<T> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.TokenType is JsonTokenType.Null ? Option<T>.None : Optional(JsonSerializer.Deserialize<T>(ref reader, options));

    public override void Write(Utf8JsonWriter writer, Option<T> value, JsonSerializerOptions options)
        => value.Match(Some: held => JsonSerializer.Serialize(writer, held, options), None: writer.WriteNullValue);
}

internal sealed class LstJson<T> : JsonConverter<Lst<T>> {
    public override bool HandleNull => false;

    public override Lst<T> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => toList(JsonSerializer.Deserialize<T[]>(ref reader, options));

    public override void Write(Utf8JsonWriter writer, Lst<T> value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, value.AsEnumerable(), options);
}

internal sealed class HashMapJson<TKey, TValue> : JsonConverter<HashMap<TKey, TValue>> where TKey : notnull {
    public override bool HandleNull => false;

    public override HashMap<TKey, TValue> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => HashMap<TKey, TValue>().AddOrUpdateRange(JsonSerializer.Deserialize<Dictionary<TKey, TValue>>(ref reader, options) ?? []);

    public override void Write(Utf8JsonWriter writer, HashMap<TKey, TValue> value, JsonSerializerOptions options)
        => JsonSerializer.Serialize<IReadOnlyDictionary<TKey, TValue>>(writer, value, options);
}

internal sealed class UnicolourJson : JsonConverter<Unicolour> {
    public override Unicolour Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<double[]>(ref reader, options) is [var red, var green, var blue, var alpha]
            ? new Unicolour(ColourSpace.RgbLinear, red, green, blue, alpha)
            : throw new JsonException($"{nameof(Unicolour)} holds no linear red, green, blue and alpha");

    public override void Write(Utf8JsonWriter writer, Unicolour value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, new[] { value.RgbLinear.R, value.RgbLinear.G, value.RgbLinear.B, value.Alpha.A }, options);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ArchivableDictionaries {

    // --- [VALUES]

    public static Fin<Option<T>> Find<T>(ArchivableDictionary source, string key) where T : notnull
        => source.TryGetValue(key, out object held) ? Conversions.Cast<T>(held, key).Map(Some) : Option<T>.None;

    public static Fin<T> Required<T>(ArchivableDictionary source, string key) where T : notnull
        => source.TryGetValue(key, out object held) ? Conversions.Cast<T>(held, key) : Fault.Of(RhinoReason.Missing, key);

    public static Fin<Unit> Set<T>(ArchivableDictionary target, string key, T value) where T : notnull
        => s_setters.TryGetValue(typeof(T), out Delegate? held) && held is Func<ArchivableDictionary, string, T, bool> set
            ? Fault.Unless(set(target, key, value), RhinoReason.Declined, key)
            : Fault.Of(RhinoReason.Mismatched, key);

    private static readonly FrozenDictionary<Type, Delegate> s_setters = new[] {
        Setter<bool>(static (target, key, value) => target.Set(key, value)),
        Setter<byte>(static (target, key, value) => target.Set(key, value)),
        Setter<sbyte>(static (target, key, value) => target.Set(key, value)),
        Setter<short>(static (target, key, value) => target.Set(key, value)),
        Setter<ushort>(static (target, key, value) => target.Set(key, value)),
        Setter<int>(static (target, key, value) => target.Set(key, value)),
        Setter<uint>(static (target, key, value) => target.Set(key, value)),
        Setter<long>(static (target, key, value) => target.Set(key, value)),
        Setter<float>(static (target, key, value) => target.Set(key, value)),
        Setter<double>(static (target, key, value) => target.Set(key, value)),
        Setter<Guid>(static (target, key, value) => target.Set(key, value)),
        Setter<string>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<bool>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<byte>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<sbyte>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<short>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<int>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<float>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<double>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<Guid>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<string>>(static (target, key, value) => target.Set(key, value)),
        Setter<Color>(static (target, key, value) => target.Set(key, value)),
        Setter<System.Drawing.Point>(static (target, key, value) => target.Set(key, value)),
        Setter<PointF>(static (target, key, value) => target.Set(key, value)),
        Setter<Rectangle>(static (target, key, value) => target.Set(key, value)),
        Setter<RectangleF>(static (target, key, value) => target.Set(key, value)),
        Setter<Size>(static (target, key, value) => target.Set(key, value)),
        Setter<SizeF>(static (target, key, value) => target.Set(key, value)),
        Setter<System.Drawing.Font>(static (target, key, value) => target.Set(key, value)),
        Setter<Rhino.Geometry.Interval>(static (target, key, value) => target.Set(key, value)),
        Setter<Point2d>(static (target, key, value) => target.Set(key, value)),
        Setter<Point3d>(static (target, key, value) => target.Set(key, value)),
        Setter<Point4d>(static (target, key, value) => target.Set(key, value)),
        Setter<Vector2d>(static (target, key, value) => target.Set(key, value)),
        Setter<Vector3d>(static (target, key, value) => target.Set(key, value)),
        Setter<BoundingBox>(static (target, key, value) => target.Set(key, value)),
        Setter<Ray3d>(static (target, key, value) => target.Set(key, value)),
        Setter<Transform>(static (target, key, value) => target.Set(key, value)),
        Setter<Plane>(static (target, key, value) => target.Set(key, value)),
        Setter<Line>(static (target, key, value) => target.Set(key, value)),
        Setter<Point3f>(static (target, key, value) => target.Set(key, value)),
        Setter<Vector3f>(static (target, key, value) => target.Set(key, value)),
        Setter<ArchivableDictionary>(static (target, key, value) => target.Set(key, value)),
        Setter<MeshingParameters>(static (target, key, value) => target.Set(key, value)),
        Setter<GeometryBase>(static (target, key, value) => target.Set(key, value)),
        Setter<ObjRef>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<ObjRef>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<GeometryBase>>(static (target, key, value) => target.Set(key, value)),
    }.ToFrozenDictionary();

    private static KeyValuePair<Type, Delegate> Setter<T>(Func<ArchivableDictionary, string, T, bool> set) => new(typeof(T), set);

    // --- [USER_DICTIONARY]

    private static readonly Lazy<Guid> s_attached = new(static () => {
        using LineCurve fresh = new();
        return fresh.UserDictionary.ParentUserData.GetType().GUID;
    });

    internal static ArchivableDictionary Held(CommonObject owner) => owner.UserData.Contains(s_attached.Value) ? owner.UserDictionary : new ArchivableDictionary();

    public static IO<Unit> Replace(DictionaryOwner owner, ArchivableDictionary source)
        => owner.Edit(target => ignore(target.ReplaceContentsWith(source.Clone())));

    // --- [RECORDS]

    public static IO<Option<T>> Read<T>(DictionaryOwner owner, DictionaryCodec<T> codec)
        => from source in owner.Read
           from stored in IO.lift(() => Find<ArchivableDictionary>(source, codec.Name))
           from record in IO.lift(stored.Traverse(codec.FromDictionary).As())
           select record.Bind(static held => held.Present);

    public static IO<Unit> Write<T>(DictionaryOwner owner, DictionaryCodec<T> codec, T value)
        => IO.lift(() => codec.ToDictionary(value)).Bind(record => owner.Edit(target =>
            from held in Find<ArchivableDictionary>(target, codec.Name)
            from current in held.Filter(stored => stored.Version > codec.Version).Match(Some: stored => Fin.Fail<Unit>(codec.Refusal(stored)), None: static () => unit)
            from set in Set(target, codec.Name, record)
            select set));

    public static IO<Unit> Remove<T>(DictionaryOwner owner, DictionaryCodec<T> codec)
        => owner.Edit(target => ignore(target.Remove(codec.Name)));

    // --- [CODECS]

    private const string JsonKey = "Json";

    public static JsonSerializerOptions Options { get; } = new JsonSerializerOptions(JsonSerializerDefaults.Strict) {
        TypeInfoResolver = new DefaultJsonTypeInfoResolver { Modifiers = { Stated } },
        IncludeFields = true,
        NumberHandling = JsonNumberHandling.AllowNamedFloatingPointLiterals,
        Converters = { new JsonStringEnumConverter(), new AbbreviatedQuantityConverter(new QuantityValueDecimalNotationConverter()), new TypeConverterJson<Color>(), new LanguageExtConverterFactory(), new SeqConverterFactory(), new UnicolourJson() },
    }.ConfigureForNodaTime(DateTimeZoneProviders.Tzdb);

    public static JsonTypeInfo<T> Info<T>() => (JsonTypeInfo<T>)Options.GetTypeInfo(typeof(T));

    private static void Stated(JsonTypeInfo info)
        => toSeq(info.Properties).Filter(static property => property.Set is null && property.AssociatedParameter is null).Strict().Iter(property => info.Properties.Remove(property));

    public static DictionaryCodec<T> Json<T>(string name, int version)
        => new(name, version,
            static value => Try.lift(() => {
                ArchivableDictionary target = new();
                target.Set(JsonKey, JsonSerializer.SerializeToUtf8Bytes(value, Options));
                return target;
            }).Run(),
            stored => Required<byte[]>(stored, JsonKey).Bind(bytes => Decoded(name, () => JsonSerializer.Deserialize<T>(bytes, Options))));

    public static Fin<T> Decoded<T>(string name, Func<T?> read)
        => Try.lift(read).Run()
            .MapFail(error => error.HasException<JsonException>() || error.HasException<NotSupportedException>() ? Fault.Of(RhinoReason.Unreadable, name, inner: error) : error)
            .Bind(value => value is { } held ? Fin.Succ(held) : Fault.Of(RhinoReason.Missing, name));
}
