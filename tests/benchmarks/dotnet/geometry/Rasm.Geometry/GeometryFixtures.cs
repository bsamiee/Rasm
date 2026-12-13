using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GeometryFixtures {

    // --- [POINTS]

    internal static ImmutableArray<Vector3D<double>> Points(int count, double min, double max, uint seed) =>
        new DeterministicLcg(seed).Generate(count, (rng, _) => {
            (double x, DeterministicLcg afterX) = rng.NextRange(min, max);
            (double y, DeterministicLcg afterY) = afterX.NextRange(min, max);
            (double z, DeterministicLcg next) = afterY.NextRange(min, max);
            return (new Vector3D<double>(x, y, z), next);
        }).Items;

    // --- [DIGESTS]

    internal static ulong Digest(string label, double total) {
        DigestValidator.RequireFiniteInRange(label, total, double.MinValue, double.MaxValue);
        return DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan<double>([total]));
    }
}
