using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Numerics.Tensors;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record BrushStroke(
    [property: Description("Doublings by which the middle shrinks above 0 and grows below")][property: Range(-16f, 16f)] float Pressure = 0f,
    [property: Description("How early the brush softens toward its rim, 0 for a hard one")][property: Range(0f, 100f)] float Falloff = 2f) {
    [Description("Middle of the way the brush went, as a share of the picture")] public Vector2 Center { get; init; } = new(0.5f);
    [Description("Way the brush moved while it pressed, in short sides")] public Vector2 Travel { get; init; }
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.2f);
    [Description("Angle the middle turns")] public Angle Turn { get; init; } = Angle.Zero;

    internal bool Idle => (float)Radius is 0f || (this is { Pressure: 0f, Travel: { X: 0f, Y: 0f } } && Turn == Angle.Zero);

    internal bool IsValid
        => TensorPrimitives.IsFiniteAll([Center.X, Center.Y, Travel.X, Travel.Y, (float)Turn.Radians]) && Pressure is >= -16f and <= 16f && Falloff is >= 0f and <= 100f;
}

public sealed record Liquify : IEffect<Liquify> {
    [Description("Strokes in the order they were drawn")] public Seq<BrushStroke> Strokes { get; init; }
    public Sampler Sampler { get; init; } = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp);

    public static Liquify Default { get; } = new() { Strokes = [new BrushStroke { Travel = new Vector2(0.06f, 0f) }] };

    public bool Idle => Strokes.ForAll(static stroke => stroke.Idle);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Strokes.Filter(static stroke => !stroke.Idle)
            .Traverse(static stroke => Fault.Unless(stroke.IsValid, ImagingReason.Range, stroke).Map(_ => stroke)).As()
            .Map(drawn => new Warp(new WarpMap.Drawn(this with { Strokes = drawn })) { Sampler = Sampler }.Result);
}
