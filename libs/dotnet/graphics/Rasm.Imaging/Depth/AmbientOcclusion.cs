using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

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
    public EffectClock Clock { get; init; } = EffectClock.Default;

    [Description("World-space spread of the filter")]
    public UnitsNet.Length Smoothing { get; init; } = UnitsNet.Length.FromMeters(0.35m);

    [Range(0f, 64f)] public float NormalPower { get; init; } = 8f;
    [Range(1, 8)] public int FilterStride { get; init; } = 2;

    bool IEffect<AmbientOcclusion>.Idle => Strength is 0f;

    public EffectNeeds Needs => new EffectNeeds { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] } + Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from valid in Fault.Unless(float.IsFinite((float)Radius.Meters) && Radius > UnitsNet.Length.Zero
               && float.IsFinite((float)Thickness.Meters) && Thickness > UnitsNet.Length.Zero && Thickness <= Radius
               && float.IsFinite((float)Smoothing.Meters) && Smoothing >= UnitsNet.Length.Zero
               && Strength is >= 0f and <= 4f && Slices is >= 1 and <= 16 && Steps is >= 1 and <= 32
               && NormalPower is >= 0f and <= 64f && FilterStride is >= 1 and <= 8, ImagingReason.Range, this)
           from surface in context.Surface
           select Some(context.Replacement(new Shading.Occlusion(surface.Camera, surface.Positions, context.Guide(PlaneRole.Normal), input, this, Clock.At(context).Period)));
}
