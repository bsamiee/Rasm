using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Shading : ProceduralField {
    public sealed record Occlusion(Camera Camera, PixelPass PositionMap, Option<PixelPass> NormalMap, PixelPass Input, AmbientOcclusion Settings) : Shading;
    public sealed record Shadow(Camera Camera, PixelPass PositionMap, Option<PixelPass> NormalMap, PixelPass Input, Vector3 Sun, SunShadow Settings) : Shading;
}

// --- [EFFECTS] -------------------------------------------------------------------------

[Description("Darkens places where visible surfaces meet")]
public sealed record AmbientOcclusion([property: Range(0f, 4f)] float Strength = 1.2f) : IEffect<AmbientOcclusion> {
    public static AmbientOcclusion Default { get; } = new();

    [Description("Farthest surface that can cast occlusion")]
    public UnitsNet.Length Radius { get; init; } = UnitsNet.Length.FromMeters(1.5m);

    [Description("Thickness assigned to a surface along the view ray")]
    public UnitsNet.Length Thickness { get; init; } = UnitsNet.Length.FromMeters(0.35m);

    [Range(1, 16)] public int Slices { get; init; } = 3;
    [Range(1, 32)] public int Steps { get; init; } = 8;
    public int Seed { get; init; }

    [Description("World-space spread of the filter")]
    public UnitsNet.Length Smoothing { get; init; } = UnitsNet.Length.FromMeters(0.35m);

    [Range(0f, 64f)] public float NormalPower { get; init; } = 8f;
    [Range(1, 8)] public int FilterStride { get; init; } = 2;

    public EffectNeeds Needs => Strength is 0f ? EffectNeeds.None : new() { Guides = [GuideRole.Depth], OptionalGuides = [GuideRole.Normal] };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Strength is 0f ? Option<EffectResult>.None :
            from valid in Fault.Unless(float.IsFinite((float)Radius.Meters) && Radius > UnitsNet.Length.Zero
                && float.IsFinite((float)Thickness.Meters) && Thickness > UnitsNet.Length.Zero && Thickness <= Radius
                && float.IsFinite((float)Smoothing.Meters) && Smoothing >= UnitsNet.Length.Zero
                && Strength is > 0f and <= 4f && Slices is >= 1 and <= 16 && Steps is >= 1 and <= 32
                && NormalPower is >= 0f and <= 64f && FilterStride is >= 1 and <= 8, ImagingReason.Range, this)
            from camera in context.View
            from depth in context.Required(GuideRole.Depth)
            let surface = new PixelPass.Positional(depth, new PositionalOperation.WorldPosition(camera, Matrix4x4.Identity))
            select Some(context.Picture(new Shading.Occlusion(camera, surface, context.Guide(GuideRole.Normal), input, this)));
}

[Description("Adds sun shadows from surfaces visible in the render")]
public sealed record SunShadow([property: Range(0f, 1f)] float Strength = 0.65f) : IEffect<SunShadow> {
    public static SunShadow Default { get; } = new();

    [Description("Uses the scene sun when no direction is set")]
    public Option<Vector3> Direction { get; init; }

    public Vector3 Up { get; init; } = Vector3.UnitZ;
    public Angle Radius { get; init; } = Angle.FromDegrees(0.2666m);

    [Description("Farthest visible surface that can cast shade")]
    public UnitsNet.Length Reach { get; init; } = UnitsNet.Length.FromMeters(12m);

    [Description("Thickness of a sampled surface along the view ray")]
    public UnitsNet.Length Thickness { get; init; } = UnitsNet.Length.FromMeters(0.45m);

    [Description("Moves the start of a shadow ray off the surface")]
    public UnitsNet.Length Bias { get; init; } = UnitsNet.Length.FromMeters(0.02m);

    [Range(1, 128)] public int Steps { get; init; } = 24;
    [Range(1, 16)] public int Samples { get; init; } = 3;
    public int Seed { get; init; }

    public EffectNeeds Needs => Strength is 0f ? EffectNeeds.None : new() { Guides = [GuideRole.Depth], OptionalGuides = [GuideRole.Normal] };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Strength is 0f ? Option<EffectResult>.None : (Direction || context.Lights.Bind(static lights => lights.Sun.Map(static sun => sun.AsVector3())))
            .Traverse(direction => Cast(input, context, direction)).As();

    private Fin<EffectResult> Cast(PixelPass input, EffectContext context, Vector3 direction)
        => from valid in Fault.Unless(direction.LengthSquared() is > 0f and < float.PositiveInfinity
               && Up.LengthSquared() is > 0f and < float.PositiveInfinity && (float)Radius.Radians is >= 0f and <= float.Pi / 2f
               && float.IsFinite((float)Reach.Meters) && Reach > UnitsNet.Length.Zero && Thickness > UnitsNet.Length.Zero && Thickness <= Reach
               && Bias >= UnitsNet.Length.Zero && Bias < Thickness
               && Strength is > 0f and <= 1f && Steps is >= 1 and <= 128 && Samples is >= 1 and <= 16, ImagingReason.Range, this)
           from camera in context.View
           from depth in context.Required(GuideRole.Depth)
           let surface = new PixelPass.Positional(depth, new PositionalOperation.WorldPosition(camera, Matrix4x4.Identity))
           select context.Picture(new Shading.Shadow(camera, surface, context.Guide(GuideRole.Normal), input, direction, this));
}
