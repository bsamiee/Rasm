using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Filtering;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class SortMetric {
    public static readonly SortMetric Hue = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Hue)));
    public static readonly SortMetric Saturation = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Saturation)));
    public static readonly SortMetric Luma = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Luma)));
}

public closed record SortOrder {
    [Description("Runs of neighboring pixels along parallel lines, each run ordered by its metric")]
    public sealed record Spans(SortMetric Metric, GradingStyle Style, Gamut Working, float Low, float High) : SortOrder {
        [Description("Direction the lines run and their pixels ascend in, 0 to the right and a quarter turn down")]
        public Angle Heading { get; init; }

        [Description("Farthest both limits stray from line to line, in the units of the metric")]
        public float Jitter { get; init; }

        [Description("Pixels after which a run ends and the next begins, 0 for no limit")]
        public int Length { get; init; }

        [Description("Share of that length by which the ends of runs stray")]
        [Range(0f, 1f)] public float Raggedness { get; init; }

        [Description("Share of the way each pixel goes to its sorted place")]
        [Range(0f, 1f)] public float Share { get; init; } = 1f;

        public int Seed { get; init; }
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
