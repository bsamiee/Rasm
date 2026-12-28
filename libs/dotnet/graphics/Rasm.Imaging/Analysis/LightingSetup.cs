using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SETUPS]

[Description("Light a photographer asks for by name: lamps around a subject, the sun of a day, or light as a picture shows it. Each lights a subject, and each shows as a picture")]
public readonly union LightingSetup(StudioRig, StudioDay, ReferenceLighting) {
    [Description("Every stock setup, each name once. One known both as lamps and as a picture is the lamps")]
    public static Seq<Preset<LightingSetup>> Presets { get; } = toSeq((
            StudioRig.Presets.Map(static preset => preset.Map<LightingSetup>(static rig => rig))
            + StudioDay.Presets.Map(static preset => preset.Map<LightingSetup>(static day => day))
            + ReferenceLighting.Presets.Map(static preset => preset.Map<LightingSetup>(static picture => picture)))
        .AsEnumerable().DistinctBy(static preset => preset.Key, StringComparer.Ordinal)).Strict();

    [Description("Form a saved setup takes in every host. A part, a gel or the whole can also stand there by the key of a stock one, or change it")]
    public static JsonTypeInfo<LightingSetup> Json => SetupJson.Info;

    [Description("Its lamps around a subject")]
    public StudioRig Rig => this switch { StudioRig rig => rig, StudioDay day => day.Rig, ReferenceLighting picture => picture.Rig };

    [Description("Its light as a picture without a subject")]
    public ReferenceLighting Picture => this switch { ReferenceLighting picture => picture, StudioRig or StudioDay => ReferenceLighting.Of(Rig) };
}

// --- [LAMPS]

public sealed partial record StudioLamp {
    [Description("Light on a card that faces it, in linear Rec.709. A white card shows as 1 before a lamp of 0 stops")]
    public Vector3 Light => Lamplight.Of(Temperature, Gel, float.Exp2(Stops));

    [Description("Whether a cone holds its light in")]
    public bool Coned => Beam.Radians < 6.2831d;

    [Description("Way toward it from the subject: right, up and toward the camera")]
    public Vector3 Toward => Lamplight.Toward(Azimuth, Elevation);

    [Description("The same lamp, seen another way from the subject")]
    public StudioLamp Placed(Vector3 toward)
        => this with { Azimuth = Angle.FromRadians(float.Atan2(toward.X, toward.Z)), Elevation = Angle.FromRadians(float.Asin(float.Clamp(toward.Y, -1f, 1f))) };
}

public sealed partial record StudioCard {
    [Description("Way toward it from the subject: right, up and toward the camera")]
    public Vector3 Toward => Lamplight.Toward(Azimuth, Elevation);
}

public sealed partial record StudioSky {
    [Description("Light on a level card, as that of a lamp")]
    public Vector3 Light => Lamplight.Of(Temperature, Gel, Level);
}

file static class Lamplight {
    internal static Vector3 Of(UnitsNet.Temperature body, Gel gel, float level) {
        Vector3 color = body.Kelvins > 0d ? gel.Light * Gamut.StandardRgb.Linear(new Wacton.Unicolour.Temperature((double)body.Kelvins).Emission(Gamut.StandardRgb)).AsVector3() : gel.Light;
        return Vector3.Dot(Gamut.StandardRgb.Luminance, color) switch { > 0f and var luminance => level / luminance * color, _ => Vector3.Zero };
    }

    internal static Vector3 Toward(Angle azimuth, Angle elevation)
        => Vector3.Transform(Vector3.UnitZ, Quaternion.CreateFromYawPitchRoll((float)azimuth.Radians, -(float)elevation.Radians, 0f));
}

// --- [DAYS]

public sealed partial record StudioDay {
    [Description("Light in lux of linear Rec.709: of the sun on a card that faces it, and of the sky alone on a level card")]
    public (Vector3 Sun, Vector3 Sky) Light {
        get {
            StudioDaylight measured = StudioDaylight.Measured;
            double[] heights = [.. measured.Rows.Map(static row => (double)row.Elevation.Radians).Distinct()];
            double[] depths = [.. measured.Rows.Take(measured.Rows.Count / heights.Length).Map(static row => (double)row.Depth)];
            (int Low, int High, float Share) height = Between(heights, (double)Elevation.Radians);
            (int Low, int High, float Share) depth = Between(depths, measured.Clear + Haze - (double)measured.Thinning.InverseMeters * (double)Altitude.Meters);
            return (
                Read(static row => new((float)row.SunRed.Lux, (float)row.SunGreen.Lux, (float)row.SunBlue.Lux)),
                Read(static row => new((float)row.SkyRed.Lux, (float)row.SkyGreen.Lux, (float)row.SkyBlue.Lux)));

            Vector3 Read(Func<StudioSunlight, Vector3> light) {
                return Vector3.Exp(Vector3.Lerp(Through(height.Low), Through(height.High), height.Share));

                Vector3 Through(int row) => Vector3.Lerp(Stated(row, depth.Low), Stated(row, depth.High), depth.Share);

                Vector3 Stated(int row, int column) => Vector3.Log(light(measured.Rows[row * depths.Length + column]));
            }
        }
    }

    [Description("The sun and its sky around a subject, exposed for a card that faces the sun, or for a level one where the sky gives more light than a low sun")]
    public StudioRig Rig {
        get {
            (Vector3 sun, Vector3 sky) = Light;
            float direct = Vector3.Dot(Gamut.StandardRgb.Luminance, sun);
            float diffuse = Vector3.Dot(Gamut.StandardRgb.Luminance, sky);
            float exposed = float.Max(direct, diffuse);
            return new() {
                Illuminance = Illuminance.FromLux(exposed),
                Sky = StudioSky.Even with { Level = diffuse / exposed, Gel = Gel.Parted(sky).Gel },
                Lamps = [StudioLamp.Sun with { Azimuth = Azimuth, Elevation = Elevation, Stops = float.Log2(direct / exposed), Gel = Gel.Parted(sun).Gel }],
                Cards = [],
            };
        }
    }

    [Description("Places a number stands between in an ascending list, with its share of the way. Past an end it is the end")]
    private static (int Low, int High, float Share) Between(double[] stops, double at) {
        int above = stops.AsSpan().BinarySearch(at) switch { >= 0 and var found => found, var next => ~next };
        (int low, int high) = (int.Max(above - 1, 0), int.Min(above, stops.Length - 1));
        return (low, high, low == high ? 0f : (float)((at - stops[low]) / (stops[high] - stops[low])));
    }
}

// --- [MATCHES]

public sealed partial record RigMatch {
    private static readonly float s_backlit = float.Log2(1.35f);

    [Description("The rig of a photograph, for any renderer to measure")]
    public Reading<StudioRig> Arranged(PixelFrame photograph) {
        Picture picture = Picture.Of(photograph, ColorEncoding.LinearSrgb);
        Picture small = new Picture.Filtered(picture, new ImageFilter.Scale(photograph.Size.Fitted(PixelExtent.Validated(256, 256).ThrowIfFail()), Resampling.Linear));
        return (picture.Read(new Measurement.Lighting()), small.Read(new Measurement.Palette(Count))).Apply((light, palette) => Arranged(light, palette)).As();
    }

    [Description("The accents take the colors of the palette past the widest, and a lamp in a role no picture tells stands as stated. A picture whose light changes nowhere gives even light alone")]
    public StudioRig Arranged(MeasuredLighting reading, Palette palette) {
        Vector3 way = reading.Direction;
        float key = Gel.Parted(reading.Key).Level;
        if (reading.Steepest <= 0f)
            return Rig with { Lamps = [], Sky = StudioSky.Even with { Gel = Filtered(reading.Key) } };

        Angle turn = StudioLamp.Default.Placed(way).Azimuth - Rig.Lamps.Find(static lamp => lamp.Role is StudioRole.Key).Map(static lamp => lamp.Azimuth).IfNone(Angle.Zero);
        return Rig with {
            Lamps = Rig.Lamps.Bind(Followed).Take(Count).Strict(),
            Cards = Rig.Cards.Map(card => card with { Azimuth = card.Azimuth + turn }).Strict(),
            Sky = Rig.Sky with { Level = key > 0f ? Rig.Sky.Level * Gel.Parted(reading.Ambient).Level / key : 0f, Gel = Filtered(reading.Ambient) },
        };

        Seq<StudioLamp> Followed(StudioLamp lamp)
            => lamp.Role switch {
                StudioRole.Key => [Lit(lamp, way, 0f, reading.Key)],
                StudioRole.Fill => [Lit(lamp, new(-way.X, 0f, way.Z), KeepsFill ? 0f : -reading.Ratio, reading.Fill)],
                StudioRole.Rim => reading.Rim.Filter(_ => reading.Backlight >= s_backlit).Map(color => Lit(lamp, new(-way.X, way.Y, -way.Z), reading.Backlight, color)).ToSeq(),
                StudioRole.Accent => palette.Colors.Skip(1).Choose(entry => Accent(lamp, entry.Place.IfNone(new Vector2(0.5f)), Gamut.StandardRgb.Linear(entry.Color).AsVector3())),
                StudioRole.Top => [lamp],
            };

        Option<StudioLamp> Accent(StudioLamp lamp, Vector2 place, Vector3 light)
            => Some(float.Log2(Gel.Parted(light).Level / key)).Filter(float.IsFinite)
                .Map(stops => Lit(lamp, Lamplight.Toward(Angle.FromRadians(float.Pi * (place.X - 0.5f)), Angle.FromRadians(float.Pi * (0.5f - place.Y))), stops, light));
    }

    private StudioLamp Lit(StudioLamp lamp, Vector3 toward, float stops, Vector3 color) => lamp.Placed(toward) with { Stops = lamp.Stops + stops, Gel = Filtered(color) };

    private Gel Filtered(Vector3 color)
        => Gel.Of(Vector3.Max(Vector3.Zero, Vector3.Lerp(Vector3.One, Gel.Parted(color).Gel.Light * Gamut.StandardRgb.Linear(Tint).AsVector3(), ColorStrength)));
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

    private JsonObject Stock(string key)
        => stock.Find(preset => string.Equals(preset.Key, key, StringComparison.Ordinal)).Bind(preset => Optional(JsonSerializer.SerializeToNode(preset.Value, members)?.AsObject()))
            .IfNone(() => throw new JsonException($"{key} is no {typeof(T).Name}"));
}

[Description("Tells a setup by the members it states, and one that only names a stock setup by that")]
file sealed class SetupConverter(JsonSerializerOptions members) : JsonConverter<LightingSetup> {
    private readonly Seq<(Type Type, FrozenSet<string> Members)> _kinds = Seq(typeof(StudioRig), typeof(StudioDay), typeof(ReferenceLighting))
        .Map(type => (type, members.GetTypeInfo(type).Properties.Select(static property => property.Name).ToFrozenSet(StringComparer.Ordinal))).Strict();

    public override LightingSetup Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonObject own = SetupJson.Stated(ref reader);
        Type kind = (_kinds.Find(row => own.Any(member => row.Members.Contains(member.Key))).Map(static row => row.Type)
                || LightingSetup.Presets.Find(preset => string.Equals(preset.Key, own["base"]?.GetValue<string>(), StringComparison.Ordinal)).Map(static preset => Held(preset.Value).GetType()))
            .IfNone(static () => throw new JsonException($"No {nameof(LightingSetup)} states these members"));
        return own.Deserialize(kind, options) switch {
            StudioRig rig => rig,
            StudioDay day => day,
            ReferenceLighting picture => picture,
            _ => throw new JsonException(kind.Name),
        };
    }

    public override void Write(Utf8JsonWriter writer, LightingSetup value, JsonSerializerOptions options) => JsonSerializer.Serialize(writer, Held(value), Held(value).GetType(), options);

    private static object Held(LightingSetup setup) => setup switch { StudioRig rig => rig, StudioDay day => day, ReferenceLighting picture => picture };
}

file static class SetupJson {
    private const string Across = "_across";

    private static readonly FrozenDictionary<Type, (Func<object> Empty, string Required)> s_setups = new Dictionary<Type, (Func<object>, string)> {
        [typeof(StudioRig)] = (static () => new StudioRig { Lamps = [], Cards = [] }, "lamps"),
        [typeof(StudioDay)] = (static () => new StudioDay(), "elevation"),
        [typeof(ReferenceLighting)] = (static () => ReferenceLighting.Unlit with { }, "tint"),
    }.ToFrozenDictionary();

    private static readonly JsonSerializerOptions s_members = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        IgnoreReadOnlyProperties = true,
        TypeInfoResolver = JsonTypeInfoResolver.Combine(LanguageExtJson.Instance, new DefaultJsonTypeInfoResolver { Modifiers = { Paired, Asked } }),
        Converters = {
            new LinearColorConverter(), new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower),
            new NumberConverter<Angle>(static radians => Angle.FromRadians(radians), static angle => (double)angle.Radians),
            new NumberConverter<Illuminance>(static lux => Illuminance.FromLux(lux), static light => (double)light.Lux),
            new NumberConverter<UnitsNet.Temperature>(static kelvins => UnitsNet.Temperature.FromKelvins(kelvins), static body => (double)body.Kelvins),
        },
    };

    internal static JsonTypeInfo<LightingSetup> Info { get; } = (JsonTypeInfo<LightingSetup>)new JsonSerializerOptions(s_members) { Converters = { new SetupConverter(s_members) } }
        .With(Gel.Presets).With(Highlight.Presets).With(Rim.Presets).With(Blinds.Presets).With(Dapples.Presets)
        .With(StudioLamp.Presets).With(StudioCard.Presets).With(StudioSky.Presets)
        .With(ReferenceLighting.Presets).With(StudioDay.Presets).With(StudioRig.Presets).GetTypeInfo(typeof(LightingSetup));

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

    [Description("Asks a part for all it holds, and a setup for what makes it one, as the rest it leaves out gives no light")]
    private static void Asked(JsonTypeInfo info) {
        Option<(Func<object> Empty, string Required)> setup = info.Kind is JsonTypeInfoKind.Object && s_setups.TryGetValue(info.Type, out (Func<object> Empty, string Required) found) ? Some(found) : None;
        toSeq(info.Properties).Filter(property => property.Set is not null && setup.ForAll(row => string.Equals(property.Name, row.Required, StringComparison.Ordinal))).Iter(static property => property.IsRequired = true);
        setup.Iter(row => {
            object empty = row.Empty();
            info.CreateObject = row.Empty;
            toSeq(info.Properties).Filter(static property => !property.IsRequired && property.Get is not null).Iter(property =>
                property.ShouldSerialize = (_, value) => value is ValueType || !Equals(value, property.Get?.Invoke(empty)));
        });
    }
}
