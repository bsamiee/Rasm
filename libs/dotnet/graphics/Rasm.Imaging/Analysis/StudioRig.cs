using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Resources;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Rasm.Editing.Values;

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

[Description("A lamp by the angles at which it stands around a subject")]
public sealed record StudioLamp(
    StudioRole Role,
    StudioEmitter Emitter,
    [property: Description("From the camera toward its right")] UnitsNet.Angle Azimuth,
    [property: Description("Above the level of the subject")] UnitsNet.Angle Elevation,
    [property: Description("Angle the lamp covers, seen from the subject")] UnitsNet.Angle Size,
    [property: Description("Light on a card that faces the lamp, in doublings over the illuminance of the rig")] float Stops,
    Option<UnitsNet.Temperature> Temperature) {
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

[Description("Lamps and cards around a subject of any size, as measured in a studio or named after a portrait pattern")]
public sealed record StudioRig(
    string Title,
    [property: Description("On a card that faces a lamp of 0 stops. Exposed for it, a white card there shows as 1")] UnitsNet.Illuminance Illuminance,
    [property: Description("Of every lamp, in radii of the subject")] float Distance,
    Seq<StudioLamp> Lamps,
    Seq<StudioCard> Cards) {
    private enum Kind { Panel, Spot, Bulb, Sun }

    private enum Shape { Ellipse, Rectangle }

    private sealed record LampRow(StudioRole Role, decimal Azimuth, decimal Elevation, decimal Size, float Stops) {
        public decimal? Kelvin { get; init; }
        public Kind Kind { get; init; }
        public Shape Shape { get; init; }
        public decimal Beam { get; init; } = 45m;
        public float Blend { get; init; } = 0.15f;

        internal StudioLamp Lamp => new(Role, (Kind, Shape) switch {
            (Kind.Panel or Kind.Spot, Shape.Ellipse) => StudioEmitter.Disc,
            (Kind.Panel or Kind.Spot, Shape.Rectangle) => StudioEmitter.Square,
            (Kind.Bulb, _) => StudioEmitter.Bulb,
            (Kind.Sun, _) => StudioEmitter.Sun,
        }, Degrees(Azimuth), Degrees(Elevation), Degrees(Size), Stops, Optional(Kelvin).Map(static kelvin => UnitsNet.Temperature.FromKelvins(kelvin))) {
            Beam = Kind is Kind.Spot ? Some(new StudioBeam(Degrees(Beam), Fraction.Create(Blend))) : None,
        };
    }

    private sealed record CardRow(decimal Azimuth, decimal Elevation, decimal Size, float Distance, float[] Color) {
        internal StudioCard Card => new(Degrees(Azimuth), Degrees(Elevation), Degrees(Size), Distance, new Vector3(Color));
    }

    private sealed record RigRow(decimal Illuminance, float Distance, LampRow[] Lamps) {
        public string? Title { get; init; }
        public CardRow[] Cards { get; init; } = [];

        internal StudioRig Named(string name) => new(
            Title ?? CultureInfo.InvariantCulture.TextInfo.ToTitleCase(name.Replace('_', ' ')), UnitsNet.Illuminance.FromLux(Illuminance), Distance,
            toSeq(Lamps).Map(static row => row.Lamp).Strict(), toSeq(Cards).Map(static row => row.Card).Strict());
    }

    private const string Resource = "light_rigs.json";

    private static readonly JsonSerializerOptions s_json = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower) },
    };

    [Description("Rigs every host offers")]
    public static Seq<StudioRig> Items { get; } = Read();

    private static Seq<StudioRig> Read() {
        using Stream source = typeof(StudioRig).Assembly.GetManifestResourceStream(Resource) ?? throw new MissingManifestResourceException(Resource);
        return toSeq(JsonNode.Parse(source)?["rigs"]?.AsObject() ?? throw new MissingManifestResourceException(Resource))
            .Map(static row => (row.Value.Deserialize<RigRow>(s_json) ?? throw new MissingManifestResourceException(row.Key)).Named(row.Key)).Strict();
    }

    private static UnitsNet.Angle Degrees(decimal angle) => UnitsNet.Angle.FromDegrees(angle);
}
