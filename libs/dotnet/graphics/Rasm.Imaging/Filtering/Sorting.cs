using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class SortMetric {
    public static readonly SortMetric Hue = new("hue", Vector3.UnitX);
    public static readonly SortMetric Saturation = new("saturation", Vector3.UnitY);
    public static readonly SortMetric Luma = new("luma", Vector3.UnitZ);

    public Vector3 Axis { get; }
}

[SmartEnum<string>]
public sealed partial class SortDirection {
    public static readonly SortDirection Right = new("right", descending: false, transposed: false);
    public static readonly SortDirection Left = new("left", descending: true, transposed: false);
    public static readonly SortDirection Down = new("down", descending: false, transposed: true);
    public static readonly SortDirection Up = new("up", descending: true, transposed: true);

    public bool Descending { get; }
    public bool Transposed { get; }

    public PixelPass Sorted(PixelPass input, SortMetric metric, GradingStyle style, Gamut working, float low, float high) =>
        new SortOrder.Spans(metric, this, style, working, low, high).Pass(input);
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record SortOrder {
    public sealed record Spans(SortMetric Metric, SortDirection Direction, GradingStyle Style, Gamut Working, float Low, float High) : SortOrder {
        public PixelPass Pass(PixelPass input) =>
            Direction.Transposed
                ? new PixelPass.Filtered(
                    new PixelPass.Sorted(new PixelPass.Filtered(input, new ImageFilter.Transpose()), this with { Direction = Direction.Descending ? SortDirection.Left : SortDirection.Right }),
                    new ImageFilter.Transpose())
                : new PixelPass.Sorted(input, this);
    }

    public sealed record Keyed : SortOrder {
        private Keyed(int channel, bool descending) => (Channel, Descending) = (channel, descending);

        public int Channel { get; }
        public bool Descending { get; }

        public static Fin<Keyed> Validated(int channel, bool descending) =>
            Fault.Unless(channel is >= 0 and < 4, ImagingReason.Range, channel).Map(_ => new Keyed(channel, descending));
    }
}
