using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Resources;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LAMPS]

public enum StudioRole { Key, Fill, Rim, Top, Accent }

public enum StudioEmitter {
    [Description("Round softbox that faces the subject")] Disc,
    [Description("Square softbox that faces the subject")] Square,
    Bulb,
    [Description("So far away that its light comes from one direction")] Sun,
}

[Description("Cone a lamp's light stays within, fading toward the edge over a share of its width")]
public sealed record StudioBeam(UnitsNet.Angle Angle, Fraction Blend);

[Description("Light of a glowing body, or white light through the gel before a lamp. Neither changes how bright the lamp is")]
public readonly union LampColor(UnitsNet.Temperature, Gel);

[Description("A lamp by the angles at which it stands around a subject")]
public sealed record StudioLamp(
    StudioRole Role,
    StudioEmitter Emitter,
    [property: Description("From the camera toward its right")] UnitsNet.Angle Azimuth,
    [property: Description("Above the level of the subject")] UnitsNet.Angle Elevation,
    [property: Description("Angle the lamp covers, seen from the subject")] UnitsNet.Angle Size,
    [property: Description("Light on a card that faces the lamp, in doublings over the illuminance of the rig")] float Stops,
    LampColor Color) {
    [Description("None for a lamp that lights every way its shape faces")]
    public Option<StudioBeam> Beam { get; init; }
}

[Description("A card that holds light back or returns it, facing the subject")]
public sealed record StudioCard(
    UnitsNet.Angle Azimuth,
    UnitsNet.Angle Elevation,
    UnitsNet.Angle Size,
    [property: Description("In radii of the subject")] float Distance,
    [property: Description("Share of light it returns, linear Rec.709")] Vector3 Color);

// --- [RIGS]

[Description("Lamps and cards around a subject of any size, as measured in a studio, named after a portrait pattern or matched to a picture")]
public sealed record StudioRig(
    string Title,
    [property: Description("On a card that faces a lamp of 0 stops. Exposed for it, a white card there shows as 1")] UnitsNet.Illuminance Illuminance,
    [property: Description("Of every lamp, in radii of the subject")] float Distance,
    Seq<StudioLamp> Lamps,
    Seq<StudioCard> Cards) {
    [Description("Rigs every host offers")]
    public static Seq<StudioRig> Items => RigDocument.Rigs;

    [Description("Even light from every side, in doublings over the illuminance of the rig")]
    public Option<(Gel Gel, float Stops)> Ambient { get; init; }
}

[Description("Rig whose key, fill, rim, accents and even light follow a picture. What no picture tells, how wide its lamps were and how far they stood, is stated here")]
public sealed record RigMatch(string Title) {
    [Description("Matches every host offers")]
    public static Seq<RigMatch> Items => RigDocument.Matches;

    [Description("Most lamps it sets: the key, the fill, the rim of a subject lit from behind, then the accents")] public int Lamps { get; init; } = 3;
    [Description("Of every lamp, in radii of the subject")] public float Distance { get; init; } = 2.5f;

    [Description("Shape of the key. The others are round softboxes")] public StudioEmitter Emitter { get; init; } = StudioEmitter.Disc;
    [Description("Cone the key stays within")] public Option<StudioBeam> Beam { get; init; }
    public UnitsNet.Angle Size { get; init; } = UnitsNet.Angle.FromDegrees(17);
    public UnitsNet.Angle FillSize { get; init; } = UnitsNet.Angle.FromDegrees(44);
    [Description("Of the rim and of each accent")] public UnitsNet.Angle RimSize { get; init; } = UnitsNet.Angle.FromDegrees(17);

    [Description("Doublings over the key. None keeps the contrast of the picture")] public Option<float> Fill { get; init; }
    [Description("Doublings over the border of the picture, where that outshines its middle. None leaves the rim out")] public Option<float> Rim { get; init; } = 0f;
    [Description("Doublings over the even light of the picture. None leaves it out")] public Option<float> Ambient { get; init; } = 0f;

    [Description("How far each gel goes from white to the color in the picture")] public Fraction ColorStrength { get; init; } = Fraction.Create(0.85f);
    [Description("Over every color of the picture, linear Rec.709")] public Vector3 Tint { get; init; } = Vector3.One;

    // --- [MATCHING]

    [Description("The rig of a photograph, for any renderer to measure")]
    public Reading<StudioRig> Arranged(PixelFrame photograph) {
        Picture picture = Picture.Of(photograph, ColorEncoding.LinearSrgb);
        Picture small = new Picture.Filtered(picture, new ImageFilter.Scale(photograph.Size.Fitted(PixelExtent.Validated(256, 256).ThrowIfFail()), Sampling.Linear));
        return (picture.Read(new Measurement.Lighting()), small.Read(new Measurement.Palette(Lamps))).Apply((light, palette) => Arranged(light, palette)).As();
    }

    [Description("The accents take the colors of the palette past the widest. A picture whose light changes nowhere gives even light alone. At the illuminance of every rig from a match a white card sends back 1 W/(m² sr)")]
    public StudioRig Arranged(MeasuredLighting reading, Palette palette) {
        (float turn, float rise) = (float.RadiansToDegrees(float.Atan2(reading.Direction.X, reading.Direction.Z)), float.RadiansToDegrees(float.Asin(float.Clamp(reading.Direction.Y, -1f, 1f))));
        Option<StudioLamp> rim =
            from offset in Rim
            from color in reading.Rim
            where reading.Backlight >= float.Log2(1.35f)
            select Lit(StudioRole.Rim, float.Ieee754Remainder(turn + 180f, 360f), rise, RimSize, reading.Backlight + offset, color);
        Seq<StudioLamp> lamps = [
            Lit(StudioRole.Key, turn, rise, Size, 0f, reading.Key) with { Emitter = Emitter, Beam = Beam },
            Lit(StudioRole.Fill, -turn, 0f, FillSize, Fill.IfNone(-reading.Ratio), reading.Fill),
            .. rim.ToSeq(),
            .. palette.Colors.Skip(1).Choose(entry => Accent(entry.Place.IfNone(new Vector2(0.5f)), Gamut.StandardRgb.Linear(entry.Color).AsVector3())),
        ];
        bool directed = reading.Steepest > 0f;
        return new(Title, UnitsNet.Illuminance.FromLux(double.Pi * 683d), Distance, directed ? lamps.Take(Lamps).Strict() : [], []) {
            Ambient = directed ? from offset in Ambient from stops in Stops(reading.Ambient) select (Filtered(reading.Ambient), stops + offset) : Some((Filtered(reading.Key), 0f)),
        };

        Option<StudioLamp> Accent(Vector2 place, Vector3 light)
            => Stops(light).Map(stops => Lit(StudioRole.Accent, 90f * (2f * place.X - 1f), 90f * (1f - 2f * place.Y), RimSize, stops, light));

        Option<float> Stops(Vector3 light) => Some(float.Log2(Peak(light) / Peak(reading.Key))).Filter(float.IsFinite);
    }

    private StudioLamp Lit(StudioRole role, float azimuth, float elevation, UnitsNet.Angle size, float stops, Vector3 color)
        => new(role, StudioEmitter.Disc, UnitsNet.Angle.FromDegrees(azimuth), UnitsNet.Angle.FromDegrees(elevation), size, stops, Filtered(color));

    private Gel Filtered(Vector3 color) {
        float peak = Peak(color);
        return Gel.Of(Vector3.Max(Vector3.Zero, Vector3.Lerp(Vector3.One, peak > 0f ? color / peak * Tint : Tint, (float)ColorStrength)));
    }

    private static float Peak(Vector3 color) => float.Max(color.X, float.Max(color.Y, color.Z));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class RigDocument {
    private enum Kind { Panel, Spot, Bulb, Sun }

    private enum Shape { Ellipse, Rectangle }

    private abstract record LightRow {
        public Kind Kind { get; init; }
        public Shape Shape { get; init; }
        public decimal Beam { get; init; } = 45m;
        public float Blend { get; init; } = 0.15f;

        internal StudioEmitter Emitter => (Kind, Shape) switch {
            (Kind.Panel or Kind.Spot, Shape.Ellipse) => StudioEmitter.Disc,
            (Kind.Panel or Kind.Spot, Shape.Rectangle) => StudioEmitter.Square,
            (Kind.Bulb, _) => StudioEmitter.Bulb,
            (Kind.Sun, _) => StudioEmitter.Sun,
        };

        internal Option<StudioBeam> Cone => Kind is Kind.Spot ? Some(new StudioBeam(Degrees(Beam), Fraction.Create(Blend))) : None;
    }

    private sealed record LampRow(StudioRole Role, decimal Azimuth, decimal Elevation, decimal Size, float Stops) : LightRow {
        public decimal? Kelvin { get; init; }

        internal StudioLamp Lamp => new(Role, Emitter, Degrees(Azimuth), Degrees(Elevation), Degrees(Size), Stops,
            Optional(Kelvin).Map<LampColor>(static kelvin => UnitsNet.Temperature.FromKelvins(kelvin)).IfNone(static () => Gel.Neutral)) { Beam = Cone };
    }

    private sealed record CardRow(decimal Azimuth, decimal Elevation, decimal Size, float Distance, float[] Color) {
        internal StudioCard Card => new(Degrees(Azimuth), Degrees(Elevation), Degrees(Size), Distance, new Vector3(Color));
    }

    private sealed record RigRow(decimal Illuminance, float Distance, LampRow[] Lamps) {
        public string? Title { get; init; }
        public CardRow[] Cards { get; init; } = [];

        internal StudioRig Named(string name) => new(Title ?? name, UnitsNet.Illuminance.FromLux(Illuminance), Distance,
            toSeq(Lamps).Map(static row => row.Lamp).Strict(), toSeq(Cards).Map(static row => row.Card).Strict());
    }

    private sealed record MatchRow(float Distance, float ColorStrength, decimal Size, float[] Tint) : LightRow {
        public decimal RimSize { get; init; } = 17m;
        public float? Fill { get; init; }
        public float? Rim { get; init; }

        internal RigMatch Named(string name) => new(name) {
            Distance = Distance, Emitter = Emitter, Beam = Cone, Size = Degrees(Size), RimSize = Degrees(RimSize),
            Fill = Optional(Fill), Rim = Optional(Rim), ColorStrength = Fraction.Create(ColorStrength), Tint = new Vector3(Tint),
        };
    }

    private const string Resource = "light_rigs.json";

    private static readonly JsonSerializerOptions s_json = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower) },
    };

    internal static Seq<StudioRig> Rigs { get; } = Read<RigRow, StudioRig>("rigs", static (row, name) => row.Named(name));

    internal static Seq<RigMatch> Matches { get; } = Read<MatchRow, RigMatch>("matches", static (row, name) => row.Named(name));

    private static Seq<T> Read<TRow, T>(string table, Func<TRow, string, T> named) {
        using Stream source = typeof(RigDocument).Assembly.GetManifestResourceStream(Resource) ?? throw new MissingManifestResourceException(Resource);
        return toSeq(JsonNode.Parse(source)?[table]?.AsObject() ?? throw new MissingManifestResourceException(table)).Map(row => named(
            row.Value.Deserialize<TRow>(s_json) ?? throw new MissingManifestResourceException(row.Key), CultureInfo.InvariantCulture.TextInfo.ToTitleCase(row.Key.Replace('_', ' ')))).Strict();
    }

    private static UnitsNet.Angle Degrees(decimal angle) => UnitsNet.Angle.FromDegrees(angle);
}
