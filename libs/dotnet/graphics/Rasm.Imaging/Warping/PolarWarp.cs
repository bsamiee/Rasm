using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Kaleidoscope([property: Range(1, int.MaxValue), Usual(2d, 12d)] int Mirrors = 3, [property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Zoom = 1f)
    : Displacement(WrapMode.Mirror), IEffect<Kaleidoscope> {
    public Angle Rotation { get; init; } = Angle.FromDegrees(90);

    public static Kaleidoscope Default { get; } = new();

    private protected override Fin<Unit> Admitted
        => Fault.Unless(Mirrors >= 1 && float.IsFinite((float)Rotation.Radians) && Zoom is > 0f and < float.PositiveInfinity, ImagingReason.Range, this);
}

public sealed record PolarCoordinates([property: Description("Unrolls rings of the source into rows, in place of wrapping its rows into rings")] bool ToRectangular = false)
    : Displacement(WrapMode.Mirror), IEffect<PolarCoordinates> {
    [Description("Angle over which the two edges of the source meet")]
    public Angle Feather { get; init; } = Angle.FromDegrees(12);

    public static PolarCoordinates Default { get; } = new();
    public static PolarCoordinates PolarToRectangular { get; } = new(ToRectangular: true);

    internal override Sampler Reading => !ToRectangular && Sampler.Across == WrapMode.Mirror ? Sampler with { Across = WrapMode.Periodic } : Sampler;
}
