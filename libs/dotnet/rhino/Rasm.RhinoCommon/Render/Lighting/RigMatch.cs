using System.Numerics;
using System.Resources;
using System.Text.Json.Nodes;
using Rasm.Imaging.Analysis;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using UnitsNet;

namespace Rasm.RhinoCommon.Render.Lighting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RigMatch {
    private static readonly double s_solarWidth = double.DegreesToRadians(0.533d);

    public static Seq<(string Name, RigMatch Match)> Named => RigDocument.Matches;

    public RigEmitter Key { get; init; } = new RigEmitter.RectangularLight();
    public int Lamps { get; init; } = 3;
    public double Distance { get; init; } = 2.5d;
    public double Softness { get; init; } = 1d;
    public double ColorStrength { get; init; } = 0.85d;
    public Vector3 Tint { get; init; } = Vector3.One;
    public Angle FillSize { get; init; } = Angle.FromDegrees(44);
    public Option<double> Fill { get; init; }
    public Option<double> Rim { get; init; } = Some(0d);
    public Option<double> Ambient { get; init; } = Some(0d);

    public Fin<Seq<RigLight>> Arranged(MeasuredValue.Lighting reading) {
        (double turn, double rise) = (90d * reading.Direction.X, 90d * reading.Direction.Y);
        double hardness = reading.Hardness;
        Angle width = Angle.FromRadians(Quantities.Exact(double.Max(s_solarWidth, 2d * double.Atan2(Softness * float.Max(0f, reading.Ratio), hardness))));
        RigEmitter panel = new RigEmitter.RectangularLight();
        Seq<Fin<RigLight>> lamps = [
            Lit(nameof(Key), Key, turn, rise, width, 0d, reading.KeyColor),
            Lit(nameof(Fill), panel, -turn, 0d, FillSize, Fill.IfNone(-reading.Ratio), reading.FillColor),
            .. Rim.Filter(_ => reading.Backlit).Map(stops => Lit(nameof(Rim), panel, double.Ieee754Remainder(turn + 180d, 360d), rise, width, stops, reading.KeyColor)).ToSeq(),
            .. reading.Clusters.Skip(1).Map((entry, index) => Lit($"Accent{index + 1}", panel, 90d * (2d * entry.Position.X - 1d), 90d * (1d - 2d * entry.Position.Y), width,
                float.Log2(Peak(entry.Color) / Peak(reading.KeyColor)), entry.Color)),
        ];
        return (hardness > 0d ? lamps.Take(Lamps) + Sky(reading).ToSeq() : [Lit(nameof(Ambient), new RigEmitter.AmbientLight(), 0d, 0d, Angle.Zero, 0d, reading.KeyColor)])
            .Traverse(static lamp => lamp).As();
    }

    private Option<Fin<RigLight>> Sky(MeasuredValue.Lighting reading)
        => from stops in Ambient
           let share = float.Log2(Peak(reading.AmbientColor) / Peak(reading.KeyColor))
           where float.IsFinite(share)
           select Lit(nameof(Ambient), new RigEmitter.AmbientLight(), 0d, 0d, Angle.Zero, share + stops, reading.AmbientColor);

    private Fin<RigLight> Lit(string role, RigEmitter emitter, double azimuth, double elevation, Angle size, double stops, Vector3 color)
        => Filtered(color).Map(filter => new RigLight(role, role, emitter, Angle.FromDegrees(Quantities.Exact(azimuth)), Angle.FromDegrees(Quantities.Exact(elevation)),
            Distance, size, stops, filter, Falloff(emitter)));

    private Fin<ColorFilter> Filtered(Vector3 color) {
        float peak = Peak(color);
        Vector3 filter = Vector3.Max(Vector3.Zero, Vector3.Lerp(Vector3.One, peak > 0f ? color / peak * Tint : Tint, (float)ColorStrength));
        return ColorFilter.Validated(filter.X, filter.Y, filter.Z);
    }

    private static float Peak(Vector3 color) => float.Max(color.X, float.Max(color.Y, color.Z));

    internal static Vector3d Falloff(RigEmitter emitter)
        => emitter is RigEmitter.DirectionalLight or RigEmitter.AmbientLight ? Light.ConstantAttenuationVector : Light.InverseSquaredAttenuationVector;
}

public sealed record RigPreset(string Name, Seq<RigLight> Lights) {
    public static Seq<RigPreset> Items => RigDocument.Rigs;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RigDocument {
    private const string Resource = "light_rigs.json";

    private static readonly JsonObject s_document = Embedded();

    internal static Seq<(string Name, RigMatch Match)> Matches { get; } = toSeq(Section("matches").Select(static row => (row.Key, Matched(Row(row.Value))))).Strict();

    internal static Seq<RigPreset> Rigs { get; } = toSeq(Section("rigs")
        .Select(static row => (row.Key, Rig: Row(row.Value))).Where(static row => !row.Rig.ContainsKey("cards"))
        .Select(static row => new RigPreset(row.Key, toSeq(row.Rig["lamps"]?.AsArray().Select((lamp, index) => Lamp(Row(lamp), index, Number(row.Rig, "distance"))) ?? []).Strict()))).Strict();

    private static RigMatch Matched(JsonObject row) => new() {
        Key = Emitter(row), Distance = Number(row, "distance"), Softness = Number(row, "softness"), ColorStrength = Number(row, "color_strength"),
        Tint = new Vector3([.. row["tint"]?.AsArray().GetValues<float>() ?? []]),
        Fill = Stated(row, "fill"), Rim = Stated(row, "rim"),
    };

    private static RigLight Lamp(JsonObject row, int index, double distance) {
        RigEmitter emitter = Emitter(row);
        string role = row["role"]?.GetValue<string>() ?? throw new MissingManifestResourceException(Resource);
        return new($"{role}{index}", role, emitter, Turned(row, "azimuth"), Turned(row, "elevation"), distance, Turned(row, "size"), Number(row, "stops"),
            Stated(row, "kelvin").Map<LightColor>(static kelvin => Temperature.FromKelvins(Quantities.Exact(kelvin))).IfNone(static () => System.Drawing.Color.White), RigMatch.Falloff(emitter));
    }

    private static RigEmitter Emitter(JsonObject row) => row["kind"]?.GetValue<string>() switch {
        "spot" => new RigEmitter.SpotLight(Turned(row, "beam") / 2, 1d - Number(row, "blend")),
        "bulb" => new RigEmitter.PointLight(),
        "sun" => new RigEmitter.DirectionalLight(),
        null => new RigEmitter.RectangularLight(),
        var kind => throw new MissingManifestResourceException(kind),
    };

    private static Angle Turned(JsonObject row, string key) => Angle.FromDegrees(Quantities.Exact(Number(row, key)));

    private static double Number(JsonObject row, string key) => Stated(row, key).IfNone(() => throw new MissingManifestResourceException(key));

    private static Option<double> Stated(JsonObject row, string key) => Optional(row[key]).Map(static node => node.GetValue<double>());

    private static JsonObject Row(JsonNode? node) => node?.AsObject() ?? throw new MissingManifestResourceException(Resource);

    private static JsonObject Section(string name) => Row(s_document[name]);

    private static JsonObject Embedded() {
        using Stream source = typeof(RigDocument).Assembly.GetManifestResourceStream(Resource) ?? throw new MissingManifestResourceException(Resource);
        return Row(JsonNode.Parse(source));
    }
}
