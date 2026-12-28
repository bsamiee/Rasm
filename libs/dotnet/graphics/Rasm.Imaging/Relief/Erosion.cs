using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Wacton.Unicolour;

namespace Rasm.Imaging.Relief;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ErosionStorm(
    UnitsNet.Length Rain,
    float Storms) {
    [Range(0f, 1f)] public float Behind { get; init; }
    public Option<Vector3> Up { get; init; }
    public Vector2 Slant { get; init; }
    [Range(0f, 1f)] public float Scatter { get; init; }
    public UnitsNet.ReciprocalLength Film { get; init; }
    public Option<(UnitsNet.Length Depth, Unicolour Color)> Fall { get; init; }
    public (UnitsNet.Length Right, UnitsNet.Length Down) Push { get; init; }
    [Range(0f, 100f)] public float Wake { get; init; }
}

public sealed record ErosionGround(
    UnitsNet.Length Travel,
    float Repose,
    float Strength) {
    public UnitsNet.Length Scale { get; init; }

    // --- [WATER]

    [Range(0f, 8f)] public float Gathering { get; init; }
    public UnitsNet.ReciprocalLength Soaking { get; init; }
    public UnitsNet.Length Drying { get; init; }
    public UnitsNet.Length Clinging { get; init; } = UnitsNet.Length.FromMillimeters(0.05d);
    public UnitsNet.ReciprocalLength Shedding { get; init; }

    // --- [WEAR]

    [Range(0f, 16f)] public float Selectivity { get; init; }
    [Range(0f, 1f)] public float Beating { get; init; }
    public UnitsNet.Length Rounding { get; init; }
    public float Capacity { get; init; }
    public UnitsNet.ReciprocalLength Abrasion { get; init; }
    public UnitsNet.ReciprocalLength Settling { get; init; }

    // --- [SUBSTANCES]

    public (UnitsNet.Length First, UnitsNet.Length Second) Dissolving { get; init; }
    public (UnitsNet.ReciprocalLength First, UnitsNet.ReciprocalLength Second) Fixing { get; init; }
    public (float First, float Second) Redissolving { get; init; }
}

public sealed record ReliefErosion(ErosionStorm Storm, ErosionGround Ground) {
    public imaging_relief_erosion Parameters() => new() {
        storm = new() {
            up = Storm.Up.IfNone(Vector3.Zero), slant = Storm.Slant, push = new Vector2((float)Storm.Push.Right.Meters, (float)Storm.Push.Down.Meters), scatter = Storm.Scatter, wake = Storm.Wake,
            rain = (float)Storm.Rain.Meters, film = (float)Storm.Film.InverseMeters, storms = Storm.Storms, behind = Storm.Behind, fall = Storm.Fall.Map(static fallen => (float)fallen.Depth.Meters).IfNone(0f),
            dust = Storm.Fall.Map(static fallen => Gamut.StandardRgb.Linear(fallen.Color).AsVector3()).IfNone(Vector3.Zero),
        },
        ground = new() {
            scale = (float)Ground.Scale.Meters, travel = (float)Ground.Travel.Meters, gathering = Ground.Gathering, soaking = (float)Ground.Soaking.InverseMeters, drying = (float)Ground.Drying.Meters,
            shedding = (float)Ground.Shedding.InverseMeters, repose = Ground.Repose, strength = Ground.Strength, selectivity = Ground.Selectivity, beating = Ground.Beating,
            rounding = (float)Ground.Rounding.Meters, capacity = Ground.Capacity, abrasion = (float)Ground.Abrasion.InverseMeters, settling = (float)Ground.Settling.InverseMeters,
            dissolving = new Vector2((float)Ground.Dissolving.First.Meters, (float)Ground.Dissolving.Second.Meters),
            fixing = new Vector2((float)Ground.Fixing.First.InverseMeters, (float)Ground.Fixing.Second.InverseMeters),
            redissolving = new Vector2(Ground.Redissolving.First, Ground.Redissolving.Second), clinging = (float)Ground.Clinging.Meters,
        },
    };
}

public sealed record Erosion(ReliefGrid Grid, ReliefErosion Process) {
    public int Channel { get; init; }
    public Option<ReliefMesh> Mesh { get; init; }

    // --- [WEATHER]

    public Option<Picture> Sky { get; init; }
    public Option<Picture> Supply { get; init; }
    public Option<Picture> Facing { get; init; }

    // --- [GROUND]

    public Option<Picture> Hardness { get; init; }
    public Option<Picture> Pores { get; init; }
    public Option<Picture> Damp { get; init; }
    public Option<Picture> Color { get; init; }
    public Option<(Picture Depth, Option<Picture> Color)> Loose { get; init; }
    public Option<Picture> Sources { get; init; }
}

public sealed record ErodedRelief(
    Picture Ground,
    Picture Runoff) {
    public Option<Picture> Soil { get; init; }
    public Option<Picture> Crust { get; init; }

    public Picture Heights => new Picture.Transformed(Ground, new ColorTransform.Affine(new Matrix4x4(1f, 1f, 1f, 0f, 1f, 1f, 1f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 1f)));
}
