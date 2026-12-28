using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A picture on the ground, seen from above, whose red says where electrons fall")]
public sealed record AuroraCurrent(string Picture) : IDomains<AuroraCurrent> {
    public static Seq<DomainRule<AuroraCurrent>> Domains { get; } = [
        DomainRule.Of(static (AuroraCurrent state) => state.Picture, static _ => EffectFiles.Picture), DomainRule.Of(static (AuroraCurrent state) => state.Energy, static _ => EffectFiles.Picture),
    ];

    [Description("Picture over the same ground whose red is a share of their energy. None gives them all of it")]
    public Option<string> Energy { get; init; }

    [Description("Its middle in meters along x and z of the ground")]
    public Vector2 Middle { get; init; }

    [Description("Half its sides in meters along both")]
    public Vector2 Half { get; init; } = new(3e5f);
}

[Description("Curtains of light a hundred kilometers and more above the ground, where electrons fall along the lines of the magnetic field and make the thin air glow")]
public sealed record Aurora {
    public static Aurora Default { get; } = new();
    public static Aurora Arc { get; } = new() { Curtains = AuroraCurtains.Arc, Samples = 96, Resolution = 1024 };

    [Description("How curtains fold, curl and break into rays, and the electrons that light them")]
    public AuroraCurtains Curtains { get; init; } = AuroraCurtains.Curtain;

    [Description("Ways curtains hang over, each a curve through places in meters along x and z of the ground")]
    public Seq<Seq<Vector2>> Ways { get; init; } = [[new(-6e5f, -9e4f), new(-2.5e5f, -1.6e5f), new(3e4f, -1.4e5f), new(2.8e5f, -1.9e5f), new(6e5f, -1.1e5f)]];

    [Description("Where electrons fall beside those ways, as a brush or a measurement gives it")]
    public Option<AuroraCurrent> Current { get; init; }

    [Description("Factor on the green light of oxygen, brightest from 100 to 150 km")] public Vector3 Green { get; init; } = Vector3.One;
    [Description("Factor on the red light of oxygen, above 200 km")] public Vector3 Red { get; init; } = Vector3.One;
    [Description("Factor on the violet and pink light of nitrogen")] public Vector3 Nitrogen { get; init; } = Vector3.One;

    [Description("Direction in the world up along the lines of the magnetic field, which the rays follow. It leans 12 degrees from straight up where auroras are common")]
    public Vector3 Axis { get; init; } = Vector3.UnitZ;

    public int Seed { get; init; }

    [Description("Most steps along a ray. Clear sky takes few of them")] [Range(8, 512)] [Usual(48d, 192d)]
    public int Samples { get; init; } = 160;

    [Description("Texels along each side of the map of the sky the curtains are held in. 2048 holds 0.08 degrees in every direction")] [Range(256, 8192)] [Usual(512d, 4096d)]
    public int Resolution { get; init; } = 2048;

    internal bool Moves
        => Curtains.Folds.Life > NodaTime.Duration.Zero || Curtains.Curls.Life > NodaTime.Duration.Zero || (Curtains.RayDepth > 0f && Curtains.RaySpeed != UnitsNet.Speed.Zero);
}
