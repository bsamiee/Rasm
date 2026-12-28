#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "mosaics.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Mosaic_frame {
    float2 scale;

    auto origin(const uint2 slots) const -> int2 {
        const float2 padding = metal::max(metal::floor(0.5F * (float2(slots) - metal::ceil(1.0F / scale))) - 1.0F, 1.0F);
        return int2(metal::floor(-0.5F / scale) - padding);
    }

    auto uv(const float2 site) const -> float2 { return site * scale + 0.5F; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto mean_color(const float4 stored) -> float4 { return stored.a > 0.0F ? float4(stored.rgb, metal::saturate(stored.a)) : float4(0.0F); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void cell_means(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]]) {
    const uint2 position = grid_position();
    const bool across = output.get_width() != input.get_width();
    const uint2 along(uint(across), uint(!across));
    const uint axis = along.y;
    const uint pixels = texture_extent(input)[axis];
    const uint cells = texture_extent(output)[axis];
    const uint low = position[axis] * pixels;
    const uint high = low + pixels;
    const uint first = low / cells;
    const uint2 start = position * along.yx + first * along;
    const float4 sum = fold(Steps<grid_longest_side>((high - 1U) / cells + 1U - first), float4(0.0F), [&](const uint index, const float4 held) {
        const uint at = (first + index) * cells;
        const uint overlap = metal::min(at + cells, high) - metal::max(at, low);
        return metal::fma(mean_color(input.read(start + index * along)), float4(float(overlap)), held);
    });
    output.write(sum / float(pixels), position);
}

[[kernel]] void mosaic_cells(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> means [[texture(2)]],
    metal::texture2d<float, metal::access::read> grout [[texture(3)]],
    constant Mosaic_finish& finish [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 source = input.read(position);
    const auto tiled = [&] {
        const uint2 size = texture_extent(means);
        const float2 period = float2(texture_extent(output)) / float2(size);
        const float2 point = shading::sample_position(position) / period;
        const uint2 cell = metal::min(uint2(point), size - 1U);
        return tiled_color(source, means.read(cell), [&] { return grout.read(uint2(0U)); }, cell_seam(metal::fract(point) - 0.5F, period), finish);
    };
    output.write(source.a == 0.0F ? source : tiled(), position);
}

[[kernel]] void mosaic_site_means(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> reference [[texture(1)]],
    metal::texture2d<float, metal::access::read> fine [[texture(2)]],
    constant Mosaic_sites& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 pixels = float2(texture_extent(reference));
    const float2 fine_size = float2(texture_extent(fine));
    const metal_voronoi_parameters voronoi = parameters.cells.voronoi;
    const Mosaic_frame frame{parameters.pitch / pixels};
    const int2 cell = frame.origin(texture_extent(output)) + int2(position);
    const Cells<Minkowski_norm> cells{{voronoi.exponent}, voronoi.randomness, 0.0F};
    const auto found = [&, field = seeded(parameters.seed)](const float2 at) __attribute__((always_inline)) { return cells(placed(at).branched(field).branched(0U)); };
    const float2 middle = float2(cell) + 0.5F;
    const float2 site = middle + found(middle).site(int2(0)).from;
    const float reach = voronoi.randomness == 0.0F ? 0.5F : 0.5F * (1.0F + voronoi.randomness) * metal::exp2(1.0F / voronoi.exponent);
    const float2 low = metal::max(frame.uv(site - reach), 0.0F);
    const float2 high = metal::min(frame.uv(site + reach), 1.0F);
    constexpr uint most_samples = 10U;
    const uint2 samples = uint2(metal::clamp(metal::ceil((high - low) * fine_size), 1.0F, float(most_samples)));
    const float2 step = (high - low) / float2(samples);
    const auto read_fine = [&](const float2 uv) __attribute__((always_inline)) {
        constexpr auto wrap = metal_wrap_mode_code_clamp;
        return bilinear(fine, metal::saturate(uv) * fine_size, wrap, wrap, float2(0.0F), [](const float4 value) { return mean_color(value); });
    };
    const auto sample = [&](const uint index, const metal::float2x4 held) {
        const uint2 tap(index % samples.x, index / samples.x);
        const float2 uv = metal::fma(float2(tap) + 0.5F, step, low);
        const auto owner = [&] { return found((uv - 0.5F) / frame.scale).first.cell; };
        const bool inside = voronoi.randomness == 0.0F || metal::all(owner() == cell);
        return inside ? metal::float2x4(held[0] + read_fine(uv), held[1] + 1.0F) : held;
    };
    const uint taps = metal::all(high > low) ? samples.x * samples.y : 0U;
    const auto mean = fold(Steps<most_samples * most_samples>(taps), metal::float2x4(0.0F), sample);
    output.write(mean[1].x > 0.0F ? mean[0] / mean[1].x : read_fine(frame.uv(site)), position);
}

[[kernel]] void mosaic_sites(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> means [[texture(2)]],
    metal::texture2d<float, metal::access::read> grout [[texture(3)]],
    constant Mosaic_sites& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 pixels = float2(texture_extent(output));
    const float pixel = 1.0F / parameters.pitch;
    const float2 point = pixel_offset(position, pixels) * pixel;
    const uint field = seeded(parameters.seed);
    const metal_noise_source_parameters cells = parameters.cells;
    const float reach = mosaic_finish_reach(parameters.finish);
    const float4 source = input.read(position);
    const float2 slots = float2(texture_extent(means));
    const auto color_at = [&](const auto image, const float2 site) {
        constexpr auto clamp = metal_wrap_mode_code_clamp;
        return bilinear(image, (site * parameters.pitch / pixels + 0.5F) * float2(texture_extent(image)), clamp, clamp);
    };
    const auto tile = [&](const float4 mean, const float3 edge) { return tiled_color(source, mean, [&] { return grout.read(uint2(0U)); }, edge, parameters.finish); };
    const float3 interior(INFINITY, 0.0F, 0.0F);
    const auto cellular = [&] {
        const auto voronoi = cells.voronoi;
        const bool plain = cells.dimensions == 2 && cells.octaves.detail == 0.0F && cells.distortion == 0.0F && voronoi.smoothness == 0.0F && voronoi.feature == metal_voronoi_feature_code_f1;
        const bool euclidean = voronoi.feature == metal_voronoi_feature_code_distance_to_edge || voronoi.feature == metal_voronoi_feature_code_n_sphere_radius;
        const Mosaic_frame frame{parameters.pitch / pixels};
        const metal::float2x2 step(pixel);

        struct Tile {
            int2 cell;
            float2 site;
            float3 edge;
        };

        const Tile hit = placed(float4(point, 0.0F, 0.0F), cells.dimensions, step, [&](const auto place) __attribute__((always_inline)) {
            const auto stray = gradient_noise(branch(field, 0U)).vector(cells.distortion);
            const auto strayed = cells.distortion != 0.0F ? place.moved(place.at + stray(place)) : place;
            const auto at = strayed.branched(field);
            const auto found = Cells<Minkowski_norm>{{euclidean ? 2.0F : voronoi.exponent}, voronoi.randomness, 0.0F}(at.branched(0U));
            const auto border = [&] {
                const auto wall = found.lifted(found.nearest_wall().gap);
                const float2 gradient = float2(wall.slope[0], wall.slope[1]) * pixel;
                const float slope = metal::length(gradient);
                return slope > 0.0F ? float3(wall.value, -gradient) / slope : interior;
            };
            const auto site = [&] { return voronoi_site(at, voronoi, cells.octaves).xy; };
            const auto local = at.at.value() + found.first.from;
            return Tile{int2(found.first.cell[0], found.first.cell[1]), plain ? float2(local[0], local[1]) : site(), reach > 0.0F ? border() : interior};
        });
        const auto assigned = [&] {
            const uint2 size = texture_extent(means);
            const uint2 slot = uint2(hit.cell - frame.origin(size));
            return metal::all(slot < size) ? means.read(slot) : color_at(input, hit.site);
        };
        return tile(plain && parameters.pitch >= 1.0F ? assigned() : color_at(means, hit.site), hit.edge);
    };
    const auto regular = [&] {
        const float2 period = pixels / slots;
        return tile(color_at(means, point), reach > 0.0F ? cell_seam(metal::fract(shading::sample_position(position) / period) - 0.5F, period) : interior);
    };
    output.write(source.a == 0.0F ? source : cells.basis == metal_noise_basis_code_voronoi ? cellular() : regular(), position);
}
