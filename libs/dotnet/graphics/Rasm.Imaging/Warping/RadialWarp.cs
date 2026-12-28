using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Numerics.Tensors;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PolarUnrolling {
    None,
    [Description("Winds the rows of the picture into rings")] Disc,
    [Description("Unrolls rings of the picture into rows")] Strip,
}

public sealed record RadialWarp([property: Description("Swelling of the middle above 0, pinching below")][property: Range(-1f, 1f)] float Swell = 0f)
    : IEffect<RadialWarp> {
    [Description("Middle as a share of the picture")] public Vector2 Center { get; init; } = new(0.5f);
    [Description("Distance from the middle at which turn and swell end")] public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);

    [Description("Shares of across and down that turn and swell leave alone. One of them whole gives a cylinder in place of a ball")] public Vector2 Held { get; init; }
    [Description("Turn at the middle")][Usual(-double.Tau, double.Tau)] public Angle Turn { get; init; } = Angle.Zero;

    [Description("How far out the turn holds before it dies away, 0 for the same turn up to the radius")][Range(0f, 100f)] public float Falloff { get; init; } = 1f;
    [Description("Arms the turn is gathered into, 0 for none")][Range(0, 1000)] public int Arms { get; init; }
    public Angle ArmAngle { get; init; } = Angle.Zero;
    [Description("Mirror lines through the middle, 0 for none")][Range(0, 1000), Usual(0d, 24d)] public int Mirrors { get; init; }
    public Angle MirrorAngle { get; init; } = Angle.FromDegrees(90);
    [Description("Doublings of size about the middle")][Range(-24f, 24f), Usual(-3d, 3d)] public float Zoom { get; init; }
    public PolarUnrolling Unrolling { get; init; }
    [Description("Angle over which the two edges of a wound picture meet")] public Angle Feather { get; init; } = Angle.FromDegrees(12);
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static RadialWarp Default { get; } = new() { Turn = Angle.FromDegrees(60) };
    public static RadialWarp Bulge { get; } = new(0.35f) { Sampler = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp) };
    public static RadialWarp Horizontal { get; } = Bulge with { Held = Vector2.UnitY };
    public static RadialWarp Vertical { get; } = Bulge with { Held = Vector2.UnitX };
    public static RadialWarp Kaleidoscope { get; } = new() { Mirrors = 3 };
    public static RadialWarp PolarCoordinates { get; } = new() { Unrolling = PolarUnrolling.Disc };
    public static RadialWarp PolarToRectangular { get; } = new() { Unrolling = PolarUnrolling.Strip };

    public bool Idle
        => this is { Mirrors: 0, Zoom: 0f, Unrolling: PolarUnrolling.None }
            && ((float)Radius is 0f || (Swell is 0f && Turn == Angle.Zero));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Fault.Unless(
                TensorPrimitives.IsFiniteAll([Center.X, Center.Y, Held.X, Held.Y, (float)Turn.Radians, (float)ArmAngle.Radians, (float)MirrorAngle.Radians, (float)Feather.Revolutions])
                    && Swell is >= -1f and <= 1f && Falloff is >= 0f and <= 100f && Arms is >= 0 and <= 1000 && Mirrors is >= 0 and <= 1000
                    && Zoom is >= -24f and <= 24f,
                ImagingReason.Range, this)
            .Map(_ => new Warp(new WarpMap.Drawn(this)) {
                Sampler = Wound && Sampler.Across == WrapMode.Mirror ? Sampler with { Across = WrapMode.Periodic } : Sampler,
                Seam = Wound ? (float)Feather.Revolutions : 0f,
            }.Result);

    private bool Wound => Unrolling is PolarUnrolling.Disc;
}
