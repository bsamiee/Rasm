using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Imaging.Color;
using Rasm.Imaging.Shading;
using Rasm.Traversals;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SETUPS]

public sealed partial record LightingSetup {
    [Description("Form a saved setup takes in every host. A part, a gel or the whole can also stand there by the key of a stock one, or change it")]
    public static JsonTypeInfo<LightingSetup> Json => SetupJson.Info;

    [Description("Every look under each name people ask for it by. A name that tells a side stands for the look with its key on that side, beside the look itself")]
    public static Seq<Preset<LightingSetup>> Named
        => Presets.Bind(static look => {
            bool right = look.Value.Lamps.Exists(static lamp => lamp.Role is LightRigRole.Key && lamp.Toward.X > 0f) != look.Value.Mirrored;
            (Seq<string> sided, Seq<string> own) = look.Synonyms.Partition(static name => Tells(name, "left") || Tells(name, "right"));
            return (look with { Synonyms = own }).Cons(sided.Map(name => look with {
                Key = name.Replace(' ', '_'),
                Title = $"{char.ToUpperInvariant(name[0])}{name[1..]}",
                Value = look.Value with { Mirrored = look.Value.Mirrored != (Tells(name, "right") != right) },
                Synonyms = [],
            }));

            static bool Tells(string name, string side) => name.Split(' ').Contains(side, StringComparer.Ordinal);
        }).Strict();
}

public sealed partial record LightGel {
    [Description("Light it lets through, in linear Rec.709")]
    public Vector3 Light => Gamut.StandardRgb.Linear(Color).AsVector3();

    [Description("Gel no brighter than white that lets a light through, in linear Rec.709, and white for none")]
    public static LightGel Of(Vector3 light) => Of(ShadingTypes.shading_light_gel_of(light));

    public static LightGel Of(shading_light_gel gel) => new() { Color = new(Gamut.StandardRgb.Configuration, ColourSpace.RgbLinear, gel.color.X, gel.color.Y, gel.color.Z) };
}

// --- [LAMPS]

public sealed partial record LightRigLamp {
    [Description("Light on a card that faces it, in linear Rec.709. A white card shows as 1 before a lamp of 0 stops")]
    public Vector3 Light => Lamplight.Of(Temperature, Gel, float.Exp2(Stops));

    [Description("Whether a cone holds its light in")]
    public bool Coned => Beam.Radians < 6.2831d;

    [Description("Way toward it from the subject: right, up and toward the camera")]
    public Vector3 Toward => Lamplight.Toward(Azimuth, Elevation);

    [Description("The same lamp, seen another way from the subject")]
    public LightRigLamp Placed(Vector3 toward)
        => this with { Azimuth = Angle.FromRadians(float.Atan2(toward.X, toward.Z)), Elevation = Angle.FromRadians(float.Asin(float.Clamp(toward.Y, -1f, 1f))) };

    public static LightRigLamp Of(shading_light_rig_lamp lamp)
        => new() {
            Role = (LightRigRole)lamp.role, Shape = (LampShape)lamp.shape, Azimuth = Angle.FromRadians(lamp.azimuth), Elevation = Angle.FromRadians(lamp.elevation),
            Distance = lamp.distance, Size = Angle.FromRadians(lamp.size), Aspect = lamp.aspect, Edge = lamp.edge, Fade = lamp.fade, Focus = lamp.focus,
            Beam = Angle.FromRadians(lamp.beam), Blend = lamp.blend, Stops = lamp.stops, Temperature = UnitsNet.Temperature.FromKelvins(lamp.temperature), Gel = LightGel.Of(lamp.gel),
        };
}

public sealed partial record LightRigCard {
    [Description("Way toward it from the subject: right, up and toward the camera")]
    public Vector3 Toward => Lamplight.Toward(Azimuth, Elevation);
}

public sealed partial record LightSky {
    [Description("Light on a level card, as that of a lamp. A clear sky multiplies that of its day by it")]
    public Vector3 Light => Lamplight.Of(Temperature, Gel, Level);

    public static LightSky Of(shading_light_sky sky)
        => new() {
            Kind = (LightSkyKind)sky.kind, Level = sky.level, Horizon = sky.horizon, Ground = sky.ground, Azimuth = Angle.FromRadians(sky.azimuth), Elevation = Angle.FromRadians(sky.elevation),
            Haze = sky.haze, Altitude = UnitsNet.Length.FromMeters(sky.altitude), Sun = sky.sun, Temperature = UnitsNet.Temperature.FromKelvins(sky.temperature), Gel = LightGel.Of(sky.gel),
        };
}

public sealed partial record Studio {
    public static Studio Of(shading_light_studio room)
        => new() {
            Sky = room.sky, Ground = room.ground, Horizon = room.horizon, HorizonHeight = room.horizon_height, HorizonWidth = room.horizon_width,
            Softbox = room.softbox, SoftboxSide = room.softbox_side, SoftboxWidth = room.softbox_width, Gradation = room.gradation,
        };

    [Description("The room as every shader of the library reads one")]
    public shading_light_studio Parameters()
        => new() {
            sky = Sky, ground = Ground, horizon = Horizon, horizon_height = HorizonHeight, horizon_width = HorizonWidth,
            softbox = Softbox, softbox_side = SoftboxSide, softbox_width = SoftboxWidth, gradation = Gradation,
        };
}

file static class Lamplight {
    internal static Vector3 Of(UnitsNet.Temperature body, LightGel gel, float level) {
        Vector3 color = body.Kelvins > 0d ? gel.Light * Gamut.StandardRgb.Linear(new Wacton.Unicolour.Temperature((double)body.Kelvins).Emission(Gamut.StandardRgb)).AsVector3() : gel.Light;
        return Vector3.Dot(Gamut.StandardRgb.Luminance, color) switch { > 0f and var luminance => level / luminance * color, _ => Vector3.Zero };
    }

    internal static Vector3 Toward(Angle azimuth, Angle elevation)
        => Vector3.Transform(Vector3.UnitZ, Quaternion.CreateFromYawPitchRoll((float)azimuth.Radians, -(float)elevation.Radians, 0f));
}

// --- [JSON]

file sealed class NumberConverter<T>(Func<double, T> read, Func<T, double> write) : JsonConverter<T> {
    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) => read(reader.GetDouble());

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) => writer.WriteNumberValue(write(value));
}

file sealed class LinearColorConverter : JsonConverter<Unicolour> {
    public override Unicolour Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<double[]>(ref reader, options) is [var red, var green, var blue]
            ? new Unicolour(Gamut.StandardRgb.Configuration, ColourSpace.RgbLinear, red, green, blue)
            : throw new JsonException("A color holds linear red, green and blue");

    public override void Write(Utf8JsonWriter writer, Unicolour value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, value.ConvertToConfiguration(Gamut.StandardRgb.Configuration).RgbLinear.Triplet.ToArray(), options);
}

file sealed class SwitchConverter : JsonConverter<bool> {
    public override bool Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) => reader.TokenType is JsonTokenType.True || (reader.TokenType is JsonTokenType.Number && reader.GetDouble() is not 0d);

    public override void Write(Utf8JsonWriter writer, bool value, JsonSerializerOptions options) => writer.WriteNumberValue(value ? 1 : 0);
}

file sealed class VectorConverter : JsonConverter<Vector3> {
    public override Vector3 Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<float[]>(ref reader, options) is [var red, var green, var blue] ? new Vector3(red, green, blue) : throw new JsonException("A light holds red, green and blue");

    public override void Write(Utf8JsonWriter writer, Vector3 value, JsonSerializerOptions options) => JsonSerializer.Serialize(writer, new[] { value.X, value.Y, value.Z }, options);
}

file sealed class StockConverter<T>(Seq<Preset<T>> stock, JsonSerializerOptions members) : JsonConverter<T> where T : class {
    private static readonly FrozenSet<string> s_about = ["base", "family", "name", "source", "synonyms", "title"];

    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => Whole(SetupJson.Stated(ref reader)).Deserialize<T>(members) ?? throw new JsonException(typeof(T).Name);

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) => JsonSerializer.Serialize(writer, value, members);

    private JsonObject Whole(JsonObject own) {
        JsonObject held = own["base"] is { } standing ? Stock(standing.GetValue<string>()) : [];
        return own.Where(static member => !s_about.Contains(member.Key)).Aggregate(held, static (sum, member) => {
            sum[member.Key] = member.Value?.DeepClone();
            return sum;
        });
    }

    [Description("The stock one of that key, or the one another of its names stands for")]
    private JsonObject Stock(string key)
        => (stock.Find(preset => string.Equals(preset.Key, key, StringComparison.Ordinal))
            || stock.Find(preset => preset.Synonyms.Exists(name => string.Equals(name.Replace(' ', '_'), key, StringComparison.Ordinal)))).Bind(preset => Optional(JsonSerializer.SerializeToNode(preset.Value, members)?.AsObject()))
            .IfNone(() => throw new JsonException($"{key} is no {typeof(T).Name}"));
}

file static class SetupJson {
    private const string Across = "_across";

    private static readonly FrozenDictionary<Type, Func<object>> s_dark = new Dictionary<Type, Func<object>> {
        [typeof(LightingSetup)] = static () => LightingSetup.Unlit with { },
        [typeof(Studio)] = static () => LightingSetup.Unlit.Room with { },
    }.ToFrozenDictionary();

    private static readonly JsonSerializerOptions s_members = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        IgnoreReadOnlyProperties = true,
        TypeInfoResolver = JsonTypeInfoResolver.Combine(LanguageExtJson.Instance, new DefaultJsonTypeInfoResolver { Modifiers = { Paired, Asked } }),
        Converters = {
            new LinearColorConverter(), new VectorConverter(), new SwitchConverter(), new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower),
            new NumberConverter<Angle>(static radians => Angle.FromRadians(radians), static angle => (double)angle.Radians),
            new NumberConverter<Illuminance>(static lux => Illuminance.FromLux(lux), static light => (double)light.Lux),
            new NumberConverter<UnitsNet.Length>(static meters => UnitsNet.Length.FromMeters(meters), static length => (double)length.Meters),
            new NumberConverter<UnitsNet.Temperature>(static kelvins => UnitsNet.Temperature.FromKelvins(kelvins), static body => (double)body.Kelvins),
        },
    };

    internal static JsonTypeInfo<LightingSetup> Info { get; } = (JsonTypeInfo<LightingSetup>)s_members
        .With(LightGel.Presets).With(LightRim.Presets).With(LightBlinds.Presets).With(LightDapples.Presets)
        .With(LightRigLamp.Presets).With(LightRigCard.Presets).With(LightSky.Presets).With(Studio.Presets)
        .With(LightingSetup.Named).GetTypeInfo(typeof(LightingSetup));

    extension(JsonSerializerOptions members) {
        private JsonSerializerOptions With<T>(Seq<Preset<T>> stock) where T : class {
            JsonSerializerOptions held = new(members);
            held.Converters.Insert(0, new StockConverter<T>(stock, members));
            return held;
        }
    }

    [Description("What a file states of a setup or a part, whose key alone stands for a stock one")]
    internal static JsonObject Stated(ref Utf8JsonReader reader) => JsonNode.Parse(ref reader) switch { JsonObject own => own, var key => new JsonObject { ["base"] = key?.DeepClone() } };

    [Description("Writes a place or a slope as one list, across and up")]
    private static void Paired(JsonTypeInfo info)
        => toSeq(info.Properties).Filter(static property => property.Name.EndsWith(Across, StringComparison.Ordinal)).Strict().Iter(across => {
            string name = across.Name[..^Across.Length];
            JsonPropertyInfo up = info.Properties.Single(property => string.Equals(property.Name, $"{name}_up", StringComparison.Ordinal));
            JsonPropertyInfo pair = info.CreateJsonPropertyInfo(typeof(float[]), name);
            pair.Get = held => new[] { across.Get?.Invoke(held), up.Get?.Invoke(held) }.OfType<float>().ToArray();
            pair.Set = (held, value) => {
                (float first, float second) = value is float[] and [var least, var most] ? (least, most) : throw new JsonException($"{name} holds two numbers");
                across.Set?.Invoke(held, first);
                up.Set?.Invoke(held, second);
            };
            info.Properties[info.Properties.IndexOf(across)] = pair;
            info.Properties.Remove(up);
        });

    [Description("Asks a part for all it holds. A setup and its room can leave out what gives no light")]
    private static void Asked(JsonTypeInfo info) {
        Option<Func<object>> dark = info.Kind is JsonTypeInfoKind.Object && s_dark.TryGetValue(info.Type, out Func<object>? stated) ? Some(stated) : None;
        toSeq(info.Properties).Filter(property => property.Set is not null && dark.IsNone).Iter(static property => property.IsRequired = true);
        dark.Iter(made => {
            object empty = made();
            info.CreateObject = made;
            toSeq(info.Properties).Filter(static property => property.Get is not null).Iter(property =>
                property.ShouldSerialize = (_, value) => value is ValueType || !Equals(value, property.Get?.Invoke(empty)));
        });
    }
}
