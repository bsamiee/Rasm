namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ShaderCosts {
    private const int SearchedCells = 2 * 3 + 2;
    private const long GaborImpulses = 8L;

    // --- [NOISE]

    extension(metal_octaves_parameters octaves) {
        internal long Folds => octaves.roughness is 0f ? 1L : 1L + (long)float.Ceiling(octaves.detail);
    }

    extension(metal_noise_source_parameters source) {
        internal long Units
            => source.basis switch {
                metal_noise_basis_code.voronoi => source.Searches * Powered(SearchedCells, source.dimensions),
                metal_noise_basis_code.gabor => GaborImpulses * Powered(3, source.dimensions),
                metal_noise_basis_code.magic => 1L + source.magic.depth,
                metal_noise_basis_code.white => Powered(3, int.Min(source.dimensions, 2)),
                metal_noise_basis_code.shard => (source.shard.count * source.octaves.Folds * Powered(3, source.dimensions)) + source.Bends,
                _ => (source.octaves.Folds * Powered(2, source.dimensions)) + source.Bends,
            };

        private long Bends => source.distortion is 0f ? 0L : long.Max(source.stages, 1L) * source.dimensions * Powered(2, source.dimensions);

        private long Searches
            => (source.voronoi.feature, source.voronoi.smoothness) switch {
                (metal_voronoi_feature_code.n_sphere_radius, _) => 2L,
                (metal_voronoi_feature_code.distance_to_edge, _) or (metal_voronoi_feature_code.f1, > 0f) => 2L * source.octaves.Folds,
                _ => source.octaves.Folds,
            };
    }

    private static long Powered(int side, int dimensions) => (long)double.Pow(side, dimensions);
}
