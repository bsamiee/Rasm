using System.ComponentModel;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Sampler(Sampling Sampling, WrapMode Across, WrapMode Down) {
    public static Sampler Default { get; } = new(Sampling.Linear, WrapMode.Mirror, WrapMode.Mirror);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Samplings {
    extension(Sampling sampling) {
        [Description("Pixels it reads to each side of a place")]
        public int Reach => sampling is Sampling.Lanczos ? 4 : (int)sampling;
    }
}
