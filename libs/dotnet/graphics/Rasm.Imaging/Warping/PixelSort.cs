using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record SortOrder {
    public sealed record Spans(PixelMeasure Measure, ColorEncoding Encoding, float Low, float High) : SortOrder {
        public bool Stops { get; init; }

        public Angle Heading { get; init; }

        public bool Descending { get; init; }

        public float Margin { get; init; }

        public float Jitter { get; init; }

        public int Length { get; init; }

        [Range(0f, 1f)] public float Raggedness { get; init; }

        [Range(0f, 1f)] public float Share { get; init; } = 1f;

        public HashSeed Seed { get; init; }

        public Point Origin { get; init; }

        public bool Moves { get; init; }

        public Option<Picture> Within { get; init; }

        public Option<Picture> Weight { get; init; }

        public Option<(Picture Vectors, shading_motion_field Field)> Motion { get; init; }

        public Option<(NodaTime.Duration Time, NodaTime.Duration Interval)> Hold { get; init; }
    }

    public sealed record Keyed : SortOrder {
        public int Channel { get; }
        public bool Descending { get; }

        private Keyed(int channel, bool descending) => (Channel, Descending) = (channel, descending);

        [MethodShape]
        public static Fin<Keyed> Validated(int channel, bool descending)
            => Fault.Unless(channel >= 0 && channel < Unsafe.SizeOf<Vector4>() / sizeof(float), ImagingReason.Range, channel).Map(_ => new Keyed(channel, descending));
    }
}

public sealed record PixelSort(
    PixelMeasure Key,
    float Low,
    [property: Usual(0d, 1d)] float High) : IEffect<PixelSort> {
    public static PixelSort Default { get; } = new(PixelMeasure.Light, 0f, 0.3f);

    public bool Stops { get; init; }

    public Angle Heading { get; init; }

    public bool Descending { get; init; }

    public Option<ShortSideLength> Length { get; init; }

    [Range(0f, 1f)] public float Raggedness { get; init; }

    [Range(0f, 1f)] public float Share { get; init; } = 1f;

    [Range(0d, double.PositiveInfinity)][Usual(0d, 0.5d)] public float Jitter { get; init; }

    public int Seed { get; init; }

    public Option<EffectReach> Reach(EffectContext context) => context.Reach(Runs(context));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Warp moves = new(new WarpMap.Offsets(new Picture.Sorted(input, Runs(context)), Matrix4x4.CreateScale(1f / context.Extent.ShortSide) with { M33 = 0f }) { Sampling = Sampling.Nearest }) {
            Sampler = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp),
        };
        return Some<EffectResult>(new EffectResult.Replacement(input.Through(moves)) { Moves = Some(moves) });
    }

    private SortOrder.Spans Runs(EffectContext context)
        => new(Key, context.Encoding, Low, High) {
            Stops = Stops, Heading = Heading, Descending = Descending, Jitter = Jitter, Raggedness = Raggedness, Share = Share, Seed = context.Seeded(Seed), Origin = context.Origin, Moves = true,
            Length = Length.Map(length => int.Max(2, (int)double.Round(length.Pixels(context.Canvas), MidpointRounding.ToEven))).IfNone(0),
        };
}
