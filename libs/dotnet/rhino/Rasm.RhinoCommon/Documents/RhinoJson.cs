using System.Drawing;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Drafting.Sheets;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Storage.Digests;
using Rasm.Storage.Serialization;
using Rhino;

namespace Rasm.RhinoCommon.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record Coordinate(UnitsNet.Angle Latitude, UnitsNet.Angle Longitude);

file sealed record CustomUnit(string Name, double MetersPerUnit);

file sealed record OfficeSheet(string Name, UnitsNet.Length Width, UnitsNet.Length Height);

file sealed record EmittedColor(Color? Diffuse = null, UnitsNet.Temperature? Temperature = null, ColorFilter? Filter = null);

file sealed record EmittedPower(UnitsNet.Power? Power = null, UnitsNet.LuminousFlux? Flux = null, UnitsNet.LuminousIntensity? Intensity = null);

file sealed class ColorJson : JsonConverter<Color> {
    private static readonly ColorConverter s_names = new();

    public override Color Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        string? text = reader.TokenType is JsonTokenType.String ? reader.GetString() : null;
        return Try.lift(() => s_names.ConvertFromInvariantString(text ?? throw new JsonException($"Expected {nameof(Color)} string"))
                is Color { IsEmpty: false } named ? Color.FromArgb(named.ToArgb()) : Color.Empty).Run()
            .IfFail(error => throw new JsonException($"Invalid {nameof(Color)} value '{text}'", error.ToException()));
    }

    public override void Write(Utf8JsonWriter writer, Color value, JsonSerializerOptions options)
        => writer.WriteStringValue(value.IsEmpty ? "" : $"#{value.ToArgb():X8}");
}

file sealed class LengthUnitJson : JsonConverter<LengthUnit> {
    public override LengthUnit Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.TokenType is JsonTokenType.StartObject
            ? JsonSerializer.Deserialize<CustomUnit>(ref reader, options) is { } custom
                ? Try.lift(() => LengthUnit.FromCustomUnitSystem(custom.Name, custom.MetersPerUnit)).Run()
                    .IfFail(static error => throw new JsonException("Invalid custom length unit", error.ToException()))
                : throw new JsonException($"{nameof(LengthUnit)} holds no name and scale")
            : JsonSerializer.Deserialize<UnitSystem>(ref reader, options) switch {
                UnitSystem.None => default,
                UnitSystem.Unset => LengthUnit.Unset,
                var system => LengthUnit.IsKnownLengthUnit(system, out LengthUnit unit) ? unit : throw new JsonException($"{system} has no length unit"),
            };

    public override void Write(Utf8JsonWriter writer, LengthUnit value, JsonSerializerOptions options) {
        UnitSystem system = value.ToUnitSystem(out double metersPerUnit);
        JsonSerializer.Serialize<object>(writer, system is UnitSystem.CustomUnits ? new CustomUnit(value.Name, metersPerUnit) : system, options);
    }
}

file sealed class SheetSizeJson : JsonConverter<SheetSize> {
    public override SheetSize Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => (reader.TokenType is JsonTokenType.String ? Published(reader.GetString())
                : Optional(JsonSerializer.Deserialize<OfficeSheet>(ref reader, options)).ToFin(Fault.Of(RhinoReason.Missing, typeof(SheetSize)))
                    .Bind(static held => SheetSize.Validated(held.Name, held.Width, held.Height)))
            .IfFail(static error => throw new JsonException(error.Message));

    public override void Write(Utf8JsonWriter writer, SheetSize value, JsonSerializerOptions options)
        => JsonSerializer.Serialize<object>(writer, SheetSize.Published.Exists(value.Equals) ? value.Name : new OfficeSheet(value.Name, value.Sides.Short, value.Sides.Long), options);

    private static Fin<SheetSize> Published(string? name)
        => SheetSize.Published.Find(size => string.Equals(size.Name, name, StringComparison.OrdinalIgnoreCase)).ToFin(Fault.Of(RhinoReason.Missing, (typeof(SheetSize), name)));
}

file sealed class StoredJson<T, TStored>(Func<TStored, Fin<T>> read, Func<T, TStored> write) : JsonConverter<T> where TStored : class {
    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => Conversions.Required(JsonSerializer.Deserialize<TStored>(ref reader, options), subject: typeof(T)).Bind(read)
            .IfFail(static error => throw new JsonException(error.Message, error.ToException()));

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) => JsonSerializer.Serialize(writer, write(value), options);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoJson {
    private static readonly UTF8Encoding s_utf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    public static JsonSerializerOptions Options { get; } = new JsonSerializerOptions(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver())) {
        Converters = {
            new ColorJson(), new LengthUnitJson(), new SheetSizeJson(),
            new StoredJson<GeoCoordinate, Coordinate>(static held => GeoCoordinate.Validated(held.Latitude, held.Longitude), static value => new Coordinate(value.Latitude, value.Longitude)),
            new StoredJson<LightColor, EmittedColor>(
                static held => held switch {
                    { Diffuse: { } diffuse } => (LightColor)diffuse,
                    { Temperature: { } temperature } => (LightColor)temperature,
                    { Filter: { } filter } => (LightColor)filter,
                    _ => Fault.Of(RhinoReason.Missing, typeof(LightColor)),
                },
                static value => value switch {
                    Color diffuse => new EmittedColor(Diffuse: diffuse),
                    UnitsNet.Temperature temperature => new EmittedColor(Temperature: temperature),
                    ColorFilter filter => new EmittedColor(Filter: filter),
                }),
            new StoredJson<LightPower, EmittedPower>(
                static held => held switch {
                    { Power: { } power } => (LightPower)power,
                    { Flux: { } flux } => (LightPower)flux,
                    { Intensity: { } intensity } => (LightPower)intensity,
                    _ => Fault.Of(RhinoReason.Missing, typeof(LightPower)),
                },
                static value => value switch {
                    UnitsNet.Power power => new EmittedPower(Power: power),
                    UnitsNet.LuminousFlux flux => new EmittedPower(Flux: flux),
                    UnitsNet.LuminousIntensity intensity => new EmittedPower(Intensity: intensity),
                }),
        },
    }.WithCases();

    public static JsonTypeInfo<T> Info<T>() => (JsonTypeInfo<T>)Options.GetTypeInfo(typeof(T));

    public static Fin<T> Decoded<T>(string name, string text) => Decoded(name, () => JsonSerializer.Deserialize<T>(text, Options));

    public static Fin<T> Decoded<T>(string name, Func<T?> read)
        => Try.lift(read).Run()
            .MapFail(error => error.HasException<JsonException>() || error.HasException<NotSupportedException>() ? Fault.Of(RhinoReason.Unreadable, name, inner: error) : error)
            .Bind(value => value is { } held ? Fin.Succ(held) : Fault.Of(RhinoReason.Missing, name));

    internal static (EncodedBytes Value, Revision Revision) StoredValue(string text) {
        EncodedBytes content = new(CodecKind.Json, Encoding.UTF8.GetBytes(text));
        return (content, content.Digest);
    }

    extension(EncodedBytes content) {
        internal Revision Digest => Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, content.Bytes.Span));

        internal Fin<string> StorageText(object subject)
            => Try.lift(() => s_utf8.GetString(content.Bytes.Span)).Run()
                .MapFail(error => Fault.Of(StorageReason.Unreadable, subject, inner: error));
    }
}
