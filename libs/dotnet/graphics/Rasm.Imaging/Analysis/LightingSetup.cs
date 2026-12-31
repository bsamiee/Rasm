using System.Collections.Generic;
using System.Numerics;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Traversals;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SETUPS]

public sealed partial record LightingSetup {
    public static JsonTypeInfo<LightingSetup> Json => SetupJson.Info;

    public static Seq<Preset<LightingSetup>> Named
        => Presets.Bind(static look => {
            bool right = look.Value.Lamps.Exists(static lamp => lamp.Role is LightRigRole.Key && lamp.Toward.X > 0f);
            (Seq<(string Name, string? Side)> sided, Seq<(string Name, string? Side)> own) = look.Synonyms
                .Map(static name => (Name: name, Side: name.Split(' ').FirstOrDefault(static word => word is "left" or "right")))
                .Strict().Partition(static alias => alias.Side is not null);
            return (look with { Synonyms = own.Map(static alias => alias.Name).Strict() }).Cons(sided.Map(alias => look with {
                Key = alias.Name.Replace(' ', '_'),
                Title = $"{char.ToUpperInvariant(alias.Name[0])}{alias.Name[1..]}",
                Value = look.Value with { Mirrored = (alias.Side is "right") != right },
                Synonyms = [],
            }));
        }).Strict();

    public static Fin<LightingSetup> Of(PixelFrame photograph, PictureRegion region, int lamps = 3, int shortSide = 32, double contrast = 16d, float radius = 0.3f, double minimumShare = 0.02d)
        => from asked in Fault.Unless(lamps >= 0 && shortSide > 0 && contrast is > 1d and < double.PositiveInfinity && radius is > 0f and < float.PositiveInfinity && minimumShare is > 0d and <= 1d,
               ImagingReason.Range, (lamps, shortSide, contrast, radius, minimumShare))
           from swatch in region.Swatch(photograph, shortSide)
           from covered in Fault.Unless(Enumerable.Range(0, swatch.Size.Width * swatch.Size.Height).Any(cell => swatch[cell].W > 0f), ImagingReason.NoSamples, swatch.Size)
           select Lit(new LightFit(swatch, contrast).Lights(lamps, radius, minimumShare));

    internal static LightingSetup Lit((Vector3 Even, Seq<(Vector2 Center, float Sharpness, Vector3 Light)> Lamps) light)
        => Unlit with {
            Sky = LightSky.Even with { Level = Vector3.Dot(Gamut.StandardRgb.Luminance, light.Even), Gel = LightGel.Of(light.Even) },
            Lamps = toSeq(light.Lamps.Map(static glow => LightRigLamp.Of(ShadingTypes.shading_light_lamp_of(glow.Center, glow.Sharpness, glow.Light)))
                    .Filter(static lamp => float.IsFinite(lamp.Stops)).OrderByDescending(static lamp => lamp.Stops))
                .Map(static (lamp, index) => index is 0 ? lamp with { Role = LightRigRole.Key } : lamp).Strict(),
        };
}

public sealed partial record LightGel {
    public Vector3 Light => Gamut.StandardRgb.Linear(Color).AsVector3();

    public static LightGel Of(Vector3 light) => Of(ShadingTypes.shading_light_gel_of(light));
    public static LightGel Of(shading_light_gel gel) => new() { Color = new(Gamut.StandardRgb.Configuration, ColourSpace.RgbLinear, gel.color.X, gel.color.Y, gel.color.Z) };
}

// --- [LAMPS]

public sealed partial record LightRigLamp {
    public Vector3 Light => Lamplight.Of(Temperature, Gel, float.Exp2(Stops));
    public bool Coned => (float)Beam.Radians < float.Tau;
    public Vector3 Toward => Lamplight.Toward(Azimuth, Elevation);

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
    public Vector3 Toward => Lamplight.Toward(Azimuth, Elevation);
}

public sealed partial record LightSky {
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

    public shading_light_studio Parameters()
        => new() {
            sky = Sky, ground = Ground, horizon = Horizon, horizon_height = HorizonHeight, horizon_width = HorizonWidth,
            softbox = Softbox, softbox_side = SoftboxSide, softbox_width = SoftboxWidth, gradation = Gradation,
        };
}

// --- [JSON]

file sealed class MemberConverter<T, TWire>(Func<TWire, T> read, Func<T, TWire> write) : JsonConverter<T> where TWire : notnull {
    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => read(JsonSerializer.Deserialize<TWire>(ref reader, options) ?? throw new JsonException(typeof(T).Name));

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) => JsonSerializer.Serialize(writer, write(value), options);
}

file sealed class SwitchConverter : JsonConverter<bool> {
    public override bool Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) => reader.TokenType is JsonTokenType.True || (reader.TokenType is JsonTokenType.Number && reader.GetDouble() is not 0d);

    public override void Write(Utf8JsonWriter writer, bool value, JsonSerializerOptions options) => writer.WriteNumberValue(value ? 1 : 0);
}

file sealed class StockConverter<T>(Seq<Preset<T>> stock, JsonSerializerOptions members) : JsonConverter<T> where T : class {
    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => (JsonNode.Parse(ref reader) switch {
            JsonObject own => Whole(own),
            null => [],
            var key => Stock(key.GetValue<string>()),
        }).Deserialize<T>(members) ?? throw new JsonException(typeof(T).Name);

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) => JsonSerializer.Serialize(writer, value, members);

    private JsonObject Whole(JsonObject own) {
        JsonObject held = own["base"] is { } standing ? Stock(standing.GetValue<string>()) : [];
        return own.Where(static member => member.Key is not ("base" or "family" or "name" or "source" or "synonyms" or "title")).Aggregate(held, static (sum, member) => {
            sum[member.Key] = member.Value?.DeepClone();
            return sum;
        });
    }

    private JsonObject Stock(string key)
        => (stock.Find(preset => string.Equals(preset.Key, key, StringComparison.Ordinal))
            || stock.Find(preset => preset.Synonyms.Exists(name => string.Equals(name.Replace(' ', '_'), key, StringComparison.Ordinal)))).Bind(preset => Optional(JsonSerializer.SerializeToNode(preset.Value, members)?.AsObject()))
            .IfNone(() => throw new JsonException($"{key} is no {typeof(T).Name}"));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Lamplight {
    internal static Vector3 Of(UnitsNet.Temperature body, LightGel gel, float level) {
        Vector3 color = body.Kelvins > 0d ? gel.Light * Gamut.StandardRgb.Linear(new Wacton.Unicolour.Temperature((double)body.Kelvins).Emission(Gamut.StandardRgb)).AsVector3() : gel.Light;
        return Vector3.Dot(Gamut.StandardRgb.Luminance, color) switch { > 0f and var luminance => level / luminance * color, _ => Vector3.Zero };
    }

    internal static Vector3 Toward(Angle azimuth, Angle elevation)
        => Vector3.Transform(Vector3.UnitZ, Quaternion.CreateFromYawPitchRoll((float)azimuth.Radians, -(float)elevation.Radians, 0f));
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
            new SwitchConverter(), new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower),
            new MemberConverter<Unicolour, double[]>(static values => values is [var red, var green, var blue]
                ? new Unicolour(Gamut.StandardRgb.Configuration, ColourSpace.RgbLinear, red, green, blue)
                : throw new JsonException("A color holds linear red, green and blue"),
                static color => color.ConvertToConfiguration(Gamut.StandardRgb.Configuration).RgbLinear.ToArray()),
            new MemberConverter<Vector3, float[]>(static values => values.Length is 3 ? new Vector3(values) : throw new JsonException("A light holds red, green and blue"),
                static light => [light.X, light.Y, light.Z]),
            new MemberConverter<Angle, double>(static radians => Angle.FromRadians(radians), static angle => (double)angle.Radians),
            new MemberConverter<Illuminance, double>(static lux => Illuminance.FromLux(lux), static light => (double)light.Lux),
            new MemberConverter<UnitsNet.Length, double>(static meters => UnitsNet.Length.FromMeters(meters), static length => (double)length.Meters),
            new MemberConverter<UnitsNet.Temperature, double>(static kelvins => UnitsNet.Temperature.FromKelvins(kelvins), static body => (double)body.Kelvins),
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
