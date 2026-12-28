using System.Globalization;
using System.Numerics;
using System.Resources;
using System.Text.Json.Nodes;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using UnitsNet;

namespace Rasm.RhinoCommon.Render.Lighting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RigMatch {
    public static Seq<(string Name, RigMatch Match)> Named { get; } = MatchDocument.Read();

    public RigEmitter Key { get; init; } = new RigEmitter.RectangularLight();
    public int Lamps { get; init; } = 3;
    public double Distance { get; init; } = 2.5d;
    public Angle Size { get; init; } = Angle.FromDegrees(17);
    public Angle RimSize { get; init; } = Angle.FromDegrees(17);
    public double ColorStrength { get; init; } = 0.85d;
    public Vector3 Tint { get; init; } = Vector3.One;
    public Angle FillSize { get; init; } = Angle.FromDegrees(44);
    public Option<double> Fill { get; init; }
    public Option<double> Rim { get; init; } = Some(0d);
    public Option<double> Ambient { get; init; } = Some(0d);

    public static Vector3d Falloff(RigEmitter emitter)
        => emitter is RigEmitter.DirectionalLight or RigEmitter.AmbientLight ? Light.ConstantAttenuationVector : Light.InverseSquaredAttenuationVector;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MatchDocument {
    private const string Resource = "light_rigs.json";

    internal static Seq<(string Name, RigMatch Match)> Read() {
        using Stream source = typeof(MatchDocument).Assembly.GetManifestResourceStream(Resource) ?? throw new MissingManifestResourceException(Resource);
        return toSeq(Row(Row(JsonNode.Parse(source))["matches"]).Select(static row =>
            (Name: CultureInfo.InvariantCulture.TextInfo.ToTitleCase(row.Key.Replace('_', ' ')), Match: Matched(Row(row.Value))))).Strict();
    }

    private static RigMatch Matched(JsonObject row) => new() {
        Key = Emitter(row), Distance = Number(row, "distance"), ColorStrength = Number(row, "color_strength"),
        Size = Degrees(Number(row, "size")), RimSize = Stated(row, "rim_size").Map(Degrees).IfNone(static () => new RigMatch().RimSize),
        Tint = new Vector3([.. row["tint"]?.AsArray().GetValues<float>() ?? []]),
        Fill = Stated(row, "fill"), Rim = Stated(row, "rim"),
    };

    private static RigEmitter Emitter(JsonObject row) => row["kind"]?.GetValue<string>() switch {
        "spot" => new RigEmitter.SpotLight(Degrees(Number(row, "beam")) / 2, 1d - Number(row, "blend")),
        "bulb" => new RigEmitter.PointLight(),
        "sun" => new RigEmitter.DirectionalLight(),
        null => new RigEmitter.RectangularLight(),
        var kind => throw new MissingManifestResourceException(kind),
    };

    private static Angle Degrees(double angle) => Angle.FromDegrees(Quantities.Exact(angle));

    private static double Number(JsonObject row, string key) => Stated(row, key).IfNone(() => throw new MissingManifestResourceException(key));

    private static Option<double> Stated(JsonObject row, string key) => Optional(row[key]).Map(static node => node.GetValue<double>());

    private static JsonObject Row(JsonNode? node) => node?.AsObject() ?? throw new MissingManifestResourceException(Resource);
}
