using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record SortOrder {
    [Description("Runs of neighboring pixels along parallel lines or along a motion, each run ordered by what its pixels measure in linear light")]
    public sealed record Spans(imaging_measure Measure, ColorEncoding Encoding, float Low, float High) : SortOrder {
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

        public int Seed { get; init; }

        [Description("Where pixels may move, in red. Everywhere when empty")]
        public Option<Picture> Within { get; init; }

        [Description("Share of that way at each place, in red")]
        public Option<Picture> Weight { get; init; }

        [Description("Vectors the runs follow in place of straight lines, and how they read")]
        public Option<(Picture Vectors, motion_field Field)> Motion { get; init; }

        [Description("Time over which runs give way to those of a new picture, through a cut as well, and the time since the frame before")]
        public Option<(NodaTime.Duration Time, NodaTime.Duration Interval)> Hold { get; init; }

        internal bool Remembers => Margin > 0f || Hold.IsSome;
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
    [property: Description("Measure that bounds each run and orders its pixels")] imaging_measure Key,
    [property: Description("Lowest measure a sorted run holds")] float Low,
    [property: Description("Highest measure a sorted run holds")][property: Usual(0d, 1d)] float High) : IEffect<PixelSort> {
    public static PixelSort Default { get; } = new(imaging_measure.light, 0f, 0.3f);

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
    public float Jitter { get; init; }

    public int Seed { get; init; }

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Fault.Unless(Jitter is >= 0f and < float.PositiveInfinity && Raggedness is >= 0f and <= 1f && Share is >= 0f and <= 1f, ImagingReason.Range, (Jitter, Raggedness, Share))
            .Map(_ => Some<EffectResult>(new Picture.Sorted(input, new SortOrder.Spans(Key, context.Encoding, Low, High) {
                Stops = Stops, Heading = Heading, Descending = Descending, Jitter = Jitter, Raggedness = Raggedness, Share = Share, Seed = Seed,
                Length = Length.Map(length => int.Max(2, (int)double.Round(length.Pixels(context.Extent), MidpointRounding.ToEven))).IfNone(0),
            })));
}
