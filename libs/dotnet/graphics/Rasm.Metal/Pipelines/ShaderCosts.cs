using Rasm.Imaging.Effects;
using Rasm.Imaging.Procedural;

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
                _ => (source.octaves.Folds + (source.distortion is 0f ? 0L : source.dimensions)) * Powered(2, source.dimensions),
            };

        private long Searches
            => (source.voronoi.feature, source.voronoi.smoothness) switch {
                (metal_voronoi_feature_code.n_sphere_radius, _) => 2L,
                (metal_voronoi_feature_code.distance_to_edge, _) or (metal_voronoi_feature_code.f1, > 0f) => 2L * source.octaves.Folds,
                _ => source.octaves.Folds,
            };
    }

    private static long Powered(int side, int dimensions) => (long)double.Pow(side, dimensions);

    // --- [POPULATIONS]

    extension(PointScatter scatter) {
        internal long Cells {
            get {
                Scatter places = scatter.Places;
                double margin = (double)float.Abs(places.Attraction) + places.Launch + places.Fall.Length() + places.Wander;
                int first = scatter.Zoom.IsSome ? -1 : 0;
                return places.Layers * toSeq(Range(first, places.Levels - first)).Sum(level => Walked((margin + scatter.Largest(int.Max(level, 0))) / double.ScaleB(places.Spacing, level)));

                static long Walked(double reach) {
                    long side = (long)double.Clamp(2d * double.Ceiling(reach) + 1d, 1d, ShadingTypes.metal_scatter_cells);
                    return side * side;
                }
            }
        }
    }

    extension(PointPopulation points) {
        internal long Cells
            => points.Elements.Cells + points.Clusters.Map(held => held.Places.Cells * (1L + (held.Shape.Knots > 0f ? held.Shape.KnotCount : 0)) * 9L * points.Elements.Places.Levels).IfNone(0L);
    }
}
