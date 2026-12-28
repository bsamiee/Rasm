using System.Drawing;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Storage.Serialization;
using Rhino;

namespace Rasm.RhinoCommon.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record Coordinate(UnitsNet.Angle Latitude, UnitsNet.Angle Longitude);

file sealed record CustomUnit(string Name, double MetersPerUnit);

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
        => writer.WriteStringValue(value.IsEmpty ? "" : string.Create(CultureInfo.InvariantCulture, $"#{value.ToArgb():X8}"));
}

file sealed class GeoCoordinateJson : JsonConverter<GeoCoordinate> {
    public override GeoCoordinate Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<Coordinate>(ref reader, options) is { } held
            ? GeoCoordinate.Validated(held.Latitude, held.Longitude).IfFail(static error => throw new JsonException(error.Message))
            : throw new JsonException($"{nameof(GeoCoordinate)} holds no latitude and longitude");

    public override void Write(Utf8JsonWriter writer, GeoCoordinate value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, new Coordinate(value.Latitude, value.Longitude), options);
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

file sealed class LightColorJson : JsonConverter<LightColor> {
    public override LightColor Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<EmittedColor>(ref reader, options) switch {
            { Diffuse: { } diffuse } => diffuse,
            { Temperature: { } temperature } => temperature,
            { Filter: { } filter } => filter,
            _ => throw new JsonException($"{nameof(LightColor)} holds no color"),
        };

    public override void Write(Utf8JsonWriter writer, LightColor value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, value switch {
            Color diffuse => new EmittedColor(Diffuse: diffuse),
            UnitsNet.Temperature temperature => new EmittedColor(Temperature: temperature),
            ColorFilter filter => new EmittedColor(Filter: filter),
        }, options);
}

file sealed class LightPowerJson : JsonConverter<LightPower> {
    public override LightPower Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<EmittedPower>(ref reader, options) switch {
            { Power: { } power } => power,
            { Flux: { } flux } => flux,
            { Intensity: { } intensity } => intensity,
            _ => throw new JsonException($"{nameof(LightPower)} holds no power"),
        };

    public override void Write(Utf8JsonWriter writer, LightPower value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, value switch {
            UnitsNet.Power power => new EmittedPower(Power: power),
            UnitsNet.LuminousFlux flux => new EmittedPower(Flux: flux),
            UnitsNet.LuminousIntensity intensity => new EmittedPower(Intensity: intensity),
        }, options);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoJson {
    public static JsonSerializerOptions Options { get; } = new JsonSerializerOptions(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver())) {
        Converters = { new ColorJson(), new UnicolourJson(), new LengthUnitJson(), new GeoCoordinateJson(), new LightColorJson(), new LightPowerJson() },
    }.WithCases();

    public static JsonTypeInfo<T> Info<T>() => (JsonTypeInfo<T>)Options.GetTypeInfo(typeof(T));

    public static Fin<T> Decoded<T>(string name, string text) => Decoded(name, () => JsonSerializer.Deserialize<T>(text, Options));

    public static Fin<T> Decoded<T>(string name, Func<T?> read)
        => Try.lift(read).Run()
            .MapFail(error => error.HasException<JsonException>() || error.HasException<NotSupportedException>() ? Fault.Of(RhinoReason.Unreadable, name, inner: error) : error)
            .Bind(value => value is { } held ? Fin.Succ(held) : Fault.Of(RhinoReason.Missing, name));
}
