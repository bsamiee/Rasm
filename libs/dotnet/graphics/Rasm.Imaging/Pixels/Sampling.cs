using System.Text.Json;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class Sampling {
    public static readonly Sampling Nearest = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Nearest)), 0, metal_sampling_code.nearest);
    public static readonly Sampling Linear = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Linear)), 1, metal_sampling_code.linear);
    public static readonly Sampling Cubic = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Cubic)), 2, metal_sampling_code.cubic);
    public static readonly Sampling Lanczos = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Lanczos)), 4, metal_sampling_code.lanczos);

    public int Reach { get; }
    public metal_sampling_code Code { get; }
}

public sealed record Sampler(Sampling Sampling, WrapMode Across, WrapMode Down) {
    public static Sampler Default { get; } = new(Sampling.Linear, WrapMode.Mirror, WrapMode.Mirror);
}
