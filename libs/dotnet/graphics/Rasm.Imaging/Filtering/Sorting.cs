using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class SortMetric {
    public static readonly SortMetric Hue = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Hue)), Vector3.UnitX);
    public static readonly SortMetric Saturation = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Saturation)), Vector3.UnitY);
    public static readonly SortMetric Luma = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Luma)), Vector3.UnitZ);

    public Vector3 Axis { get; }
}

[SmartEnum<string>]
public sealed partial class SortDirection {
    public static readonly SortDirection Right = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Right)), descending: false, transposed: false);
    public static readonly SortDirection Left = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Left)), descending: true, transposed: false);
    public static readonly SortDirection Down = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Down)), Right.Descending, transposed: true);
    public static readonly SortDirection Up = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Up)), Left.Descending, transposed: true);

    public bool Descending { get; }
    public bool Transposed { get; }

    public PixelPass Sorted(PixelPass input, SortMetric metric, GradingStyle style, Gamut working, float low, float high, float jitter = 0f, int seed = 0)
        => new SortOrder.Spans(metric, this, style, working, low, high, jitter, seed).Pass(input);
}

public closed record SortOrder {
    public sealed record Spans(SortMetric Metric, SortDirection Direction, GradingStyle Style, Gamut Working, float Low, float High, float Jitter = 0f, int Seed = 0) : SortOrder {
        private static readonly ImageFilter.Transpose s_transpose = new();

        public PixelPass Pass(PixelPass input)
            => Direction.Transposed
                ? new PixelPass.Filtered(
                    new PixelPass.Sorted(new PixelPass.Filtered(input, s_transpose), this with { Direction = Direction.Descending ? SortDirection.Left : SortDirection.Right }),
                    s_transpose)
                : new PixelPass.Sorted(input, this);
    }

    public sealed record Keyed : SortOrder {
        private Keyed(int channel, bool descending) => (Channel, Descending) = (channel, descending);

        public int Channel { get; }
        public bool Descending { get; }

        [MethodShape]
        public static Fin<Keyed> Validated(int channel, bool descending)
            => Fault.Unless(channel >= 0 && channel < Unsafe.SizeOf<Vector4>() / sizeof(float), ImagingReason.Range, channel).Map(_ => new Keyed(channel, descending));
    }
}
