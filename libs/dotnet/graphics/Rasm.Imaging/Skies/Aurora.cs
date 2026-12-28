using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AuroraCurrent(string Picture) : IDomains<AuroraCurrent> {
    public static Seq<DomainRule<AuroraCurrent>> Domains { get; } = [
        DomainRule.Of(static (AuroraCurrent state) => state.Picture, static _ => EffectFiles.Picture), DomainRule.Of(static (AuroraCurrent state) => state.Energy, static _ => EffectFiles.Picture),
    ];

    public Option<string> Energy { get; init; }

    public Vector2 Middle { get; init; }

    public Vector2 Half { get; init; } = new(3e5f);
}

public sealed record Aurora {
    public static Aurora Default { get; } = new();
    public static Aurora Arc { get; } = new() { Curtains = AuroraCurtains.Arc, Samples = 96, Resolution = 1024 };

    public AuroraCurtains Curtains { get; init; } = AuroraCurtains.Curtain;

    public Seq<Seq<Vector2>> Ways { get; init; } = [[new(-6e5f, -9e4f), new(-2.5e5f, -1.6e5f), new(3e4f, -1.4e5f), new(2.8e5f, -1.9e5f), new(6e5f, -1.1e5f)]];

    public Option<AuroraCurrent> Current { get; init; }

    public Vector3 Green { get; init; } = Vector3.One;
    public Vector3 Red { get; init; } = Vector3.One;
    public Vector3 Nitrogen { get; init; } = Vector3.One;

    public Vector3 Axis { get; init; } = Vector3.UnitZ;

    public int Seed { get; init; }

    [Range(8, 512)]
    [Usual(48d, 192d)]
    public int Samples { get; init; } = 160;

    [Range(256, 8192)]
    [Usual(512d, 4096d)]
    public int Resolution { get; init; } = 2048;

    internal bool Moves
        => Curtains.Folds.Life > NodaTime.Duration.Zero || Curtains.Curls.Life > NodaTime.Duration.Zero || (Curtains.RayDepth > 0f && Curtains.RaySpeed != UnitsNet.Speed.Zero);
}
