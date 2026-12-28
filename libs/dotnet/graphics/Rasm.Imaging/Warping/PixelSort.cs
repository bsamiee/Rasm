using System.ComponentModel;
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
    [Description("Runs of neighboring pixels along parallel lines or along a motion, each run ordered by what its pixels measure in linear light")]
    public sealed record Spans(PixelMeasure Measure, ColorEncoding Encoding, float Low, float High) : SortOrder {
        [Description("Limits, margin and jitter count in stops of light")]
        public bool Stops { get; init; }

        [Description("Direction the lines run and their pixels ascend in, 0 to the right and a quarter turn down")]
        public Angle Heading { get; init; }

        [Description("Whether each run starts at its greatest value")]
        public bool Descending { get; init; }

        [Description("Distance past a limit at which a pixel that was in a run leaves it, so grain at the limit splits no run from frame to frame")]
        public float Margin { get; init; }

        [Description("Farthest both limits stray from line to line, in the unit of the measure")]
        public float Jitter { get; init; }

        [Description("Pixels after which a run ends and the next begins, 0 for no limit")]
        public int Length { get; init; }

        [Description("Share of that length by which the ends of runs stray")]
        [Range(0f, 1f)] public float Raggedness { get; init; }

        [Description("Share of the way each pixel goes to its sorted place")]
        [Range(0f, 1f)] public float Share { get; init; } = 1f;

        public HashSeed Seed { get; init; }

        [Description("First pixel of the picture in the whole one, from whose corner lines and runs count")]
        public Point Origin { get; init; }

        [Description("Gives the way from each pixel to the one it takes, in pixels right and down, in place of the sorted picture")]
        public bool Moves { get; init; }

        [Description("Where pixels may move, in red. Everywhere when empty")]
        public Option<Picture> Within { get; init; }

        [Description("Share of that way at each place, in red")]
        public Option<Picture> Weight { get; init; }

        [Description("Vectors the runs follow in place of straight lines, and how they read")]
        public Option<(Picture Vectors, shading_motion_field Field)> Motion { get; init; }

        [Description("Time over which runs give way to those of a new picture, through a cut as well, and the time since the frame before")]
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
    [property: Description("Measure that bounds each run and orders its pixels")] PixelMeasure Key,
    [property: Description("Lowest measure a sorted run holds")] float Low,
    [property: Description("Highest measure a sorted run holds")][property: Usual(0d, 1d)] float High) : IEffect<PixelSort> {
    public static PixelSort Default { get; } = new(PixelMeasure.Light, 0f, 0.3f);

    [Description("Limits and jitter count in stops of light")]
    public bool Stops { get; init; }

    [Description("Direction the lines run and their pixels ascend in, 0 to the right and a quarter turn down")]
    public Angle Heading { get; init; }

    [Description("Whether each run starts at its greatest value")]
    public bool Descending { get; init; }

    [Description("Length after which a run ends and the next begins")]
    public Option<ShortSideLength> Length { get; init; }

    [Description("Share of that length by which the ends of runs stray")]
    [Range(0f, 1f)] public float Raggedness { get; init; }

    [Description("Share of the way each pixel goes to its sorted place")]
    [Range(0f, 1f)] public float Share { get; init; } = 1f;

    [Description("Maximum random shift of the sort thresholds on each row, in the selected key's units")]
    [Range(0d, double.PositiveInfinity), Usual(0d, 0.5d)] public float Jitter { get; init; }

    public int Seed { get; init; }

    public Option<EffectReach> Reach(EffectContext context) => context.Reads.Bind(reads => reads(Runs(context)).ToOption());

    [Description("The moves of the sort as a map, so a chain of warps with a sort in it reads the picture once, and the planes of the scene go along. A mix fades from the picture to the sorted one, where Share stops pixels on their way")]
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
