using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;

namespace Rasm.Imaging.Effects.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Kaleidoscope([property: Range(1, int.MaxValue)] int Mirrors = 3, [property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Zoom = 1f)
    : IEffect<Kaleidoscope>, IDomains<Kaleidoscope> {
    public static Seq<DomainRule<Kaleidoscope>> Domains { get; } = [
        DomainRule.Of(static (Kaleidoscope state) => state.Mirrors, static _ => Scale.Count.Above(1d) with { Usual = Some((2d, 12d)) }),
    ];

    public Angle Rotation { get; init; } = Angle.FromDegrees(90);
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static Kaleidoscope Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Displacement.Kaleidoscope.Validated(Mirrors, (float)Rotation.Radians, Zoom).Map(mirrors => Some(Resampling.Displaced(mirrors, Center)));
}

public sealed record PolarCoordinates : IEffect<PolarCoordinates> {
    public PolarConversion Conversion { get; init; } = PolarConversion.RectangularToPolar;
    public Vector2 Center { get; init; } = new(0.5f);
    public Resampling Resampling { get; init; } = Resampling.Default;

    [Description("Angle over which the two edges of the source meet")]
    public Angle Feather { get; init; } = Angle.FromDegrees(12);

    public static PolarCoordinates Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Some<EffectResult>(new EffectResult.Movement(new CoordinateMap.Polar(Conversion.Inverse, Center, Resampling.Sampling,
            Conversion.Inverse && Resampling.Wrap == WrapMode.Mirror ? (WrapMode.Periodic, Resampling.Wrap) : Resampling.Edges) { Feather = Feather }));
}

[SmartEnum<string>]
public sealed partial class PolarConversion {
    public static readonly PolarConversion RectangularToPolar = new("rectangular-to-polar", inverse: true);
    public static readonly PolarConversion PolarToRectangular = new("polar-to-rectangular", inverse: false);

    public bool Inverse { get; }
}
