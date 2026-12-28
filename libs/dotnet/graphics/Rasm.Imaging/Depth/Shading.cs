using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Shading : ProceduralField {
    public sealed record Occlusion(Camera Camera, Picture PositionMap, Option<Picture> NormalMap, Picture Input, AmbientOcclusion Settings, uint Period) : Shading;
    public sealed record Shadow(Camera Camera, Picture PositionMap, Option<Picture> NormalMap, Picture Input, Vector3 Sun, SunShadow Settings, uint Period) : Shading;
}

[Description("Darkens places where visible surfaces meet")]
public sealed record AmbientOcclusion([property: Range(0f, 4f)] float Strength = 1.2f) : IEffect<AmbientOcclusion> {
    public static AmbientOcclusion Default { get; } = new();

    [Description("Farthest surface that can cast occlusion")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Radius { get; init; } = UnitsNet.Length.FromMeters(1.5m);

    [Description("Thickness assigned to a surface along the view ray")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Thickness { get; init; } = UnitsNet.Length.FromMeters(0.35m);

    [Range(1, 16)] public int Slices { get; init; } = 3;
    [Range(1, 32)] public int Steps { get; init; } = 8;
    public int Seed { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    [Description("World-space spread of the filter")]
    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Smoothing { get; init; } = UnitsNet.Length.FromMeters(0.35m);

    [Range(0f, 64f)] public float NormalPower { get; init; } = 8f;
    [Range(1, 8)] public int FilterStride { get; init; } = 2;

    bool IEffect<AmbientOcclusion>.Idle => Strength is 0f;

    public EffectNeeds Needs => new EffectNeeds { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] } + Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from fits in Fault.Unless(Thickness <= Radius, ImagingReason.Range, (Thickness, Radius))
           from surface in context.Surface
           select Some(context.Replacement(new Shading.Occlusion(surface.Camera, surface.Positions, context.Guide(PlaneRole.Normal), input, this, Clock.At(context).Period)));
}

[Description("Adds sun shadows from surfaces visible in the render")]
public sealed record SunShadow([property: Range(0f, 1f)] float Strength = 0.65f) : IEffect<SunShadow> {
    public static SunShadow Default { get; } = new();

    [Description("Uses the scene sun when no direction is set")]
    public Option<Vector3> Direction { get; init; }

    public Vector3 Up { get; init; } = Vector3.UnitZ;
    [Range(0d, double.Pi / 2d)] public Angle Radius { get; init; } = Angle.FromDegrees(0.2666m);

    [Description("Farthest visible surface that can cast shade")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Reach { get; init; } = UnitsNet.Length.FromMeters(12m);

    [Description("Thickness of a sampled surface along the view ray")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Thickness { get; init; } = UnitsNet.Length.FromMeters(0.45m);

    [Description("Moves the start of a shadow ray off the surface")]
    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Bias { get; init; } = UnitsNet.Length.FromMeters(0.02m);

    [Description("Shares of the thickness over which a shadow grows in and dies out")]
    [Range(0f, 1f)] public (float Near, float Far) Softness { get; init; } = (0.2f, 0.35f);

    [Description("Share of the reach over which shade fades out")]
    [Range(0f, 1f)] public float Fade { get; init; } = 0.25f;

    [Description("Cosine to the sun below which shade fades on its own surface")]
    [Range(0f, 1f)] public float Grazing { get; init; } = 0.15f;

    [Range(1, 128)] public int Steps { get; init; } = 24;
    [Range(1, 16)] public int Samples { get; init; } = 3;
    public int Seed { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    bool IEffect<SunShadow>.Idle => Strength is 0f;

    public EffectNeeds Needs => new EffectNeeds { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] } + Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => (Direction || context.Lights.Bind(static lights => lights.Sun.Map(static sun => sun.AsVector3())))
            .Traverse(direction => Cast(input, context, direction)).As();

    private Fin<EffectResult> Cast(Picture input, EffectContext context, Vector3 direction)
        => from valid in Fault.Unless(direction.LengthSquared() is > 0f and < float.PositiveInfinity
               && Up.LengthSquared() is > 0f and < float.PositiveInfinity && Thickness <= Reach && Bias < Thickness, ImagingReason.Range, (direction, Up, Bias, Thickness, Reach))
           from surface in context.Surface
           select context.Replacement(new Shading.Shadow(surface.Camera, surface.Positions, context.Guide(PlaneRole.Normal), input, direction, this, Clock.At(context).Period));
}
