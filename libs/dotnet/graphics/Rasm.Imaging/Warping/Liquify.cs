using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record BrushStroke(
    [property: Description("Stops the middle grows below 0 or shrinks above it")] float Pressure = 0f,
    [property: Description("Power by which the brush softens to its rim")][property: Range(0f, float.MaxValue)] float Falloff = 2f) : Displacement(WrapMode.Clamp) {
    [Description("Way the brush moved while it pressed, in short sides")]
    public Vector2 Travel { get; init; }
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.2f);
    [Description("Angle the middle turns")]
    public Angle Turn { get; init; } = Angle.Zero;

    public override bool Idle => (float)Radius is 0f || (Pressure is 0f && Travel == Vector2.Zero && (float)Turn.Radians is 0f);
}

public sealed record Liquify : IEffect<Liquify> {
    [Description("Strokes in the order they were drawn")]
    public Seq<BrushStroke> Strokes { get; init; }
    public Sampler Sampler { get; init; } = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp);

    public static Liquify Default { get; } = new() { Strokes = [new BrushStroke { Travel = new Vector2(0.06f, 0f) }] };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        Seq<CoordinateMap> moves = Strokes.Filter(static stroke => !stroke.Idle)
            .Map(CoordinateMap (stroke) => new CoordinateMap.Displaced(stroke with { Sampler = Sampler }, context.Extent)).Strict();
        return moves.Head.Map(EffectResult (first) => new EffectResult.Movement(
            moves.Tail.Fold(first, static (earlier, later) => new CoordinateMap.Composed(earlier, later))));
    }
}
