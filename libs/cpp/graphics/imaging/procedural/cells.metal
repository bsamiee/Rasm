#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/procedural/cells.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Mosaic_hit {
    float value;
    float2 site;
    int2 cell;
};

struct Mosaic_ranked {
    Mosaic_hit first;
    Mosaic_hit second;
};

struct Mosaic_frame {
    float2 scale;
    float center;

    auto origin() const -> int2 { return int2(metal::floor(-0.5F / scale - center)) - 1; }
    auto uv(const float2 site) const -> float2 { return (site + center) * scale + 0.5F; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto mosaic_cell_bound(const float2 point, const float2 cell, const float randomness) -> float {
    return metal::length_squared(metal::max(metal::max(cell - point, point - (cell + randomness)), 0.0F));
}

inline auto mosaic_ranked(const Lattice_point lattice, const metal_voronoi_parameters cells, const uint field) -> Mosaic_ranked {
    const Mosaic_hit farthest{INFINITY, float2(0.0F), int2(0)};
    const auto nearer = [&](const Mosaic_ranked held, const float4 offset) {
        const float4 site = cell_site(lattice.cell, offset, 2, cells.randomness, field);
        const float order = cell_order(site - lattice.local, 2, cells.exponent);
        const Mosaic_hit found{order, site.xy, lattice_neighbor(lattice.cell, offset).xy};
        return order < held.first.value ? Mosaic_ranked{found, held.first} : order < held.second.value ? Mosaic_ranked{held.first, found} : held;
    };
    const Mosaic_ranked empty{farthest, farthest};
    const auto identity = [](const Mosaic_ranked nearest) { return nearest; };
    const auto euclidean = [&](const Mosaic_ranked held, const float4 offset) {
        return mosaic_cell_bound(lattice.local.xy, offset.xy, cells.randomness) < held.second.value ? nearer(held, offset) : held;
    };
    return cells.exponent == 2.0F && cells.randomness > 0.0F ? lattice_fold<5>(empty, 2, euclidean, identity) : lattice_fold<3>(empty, 2, nearer, identity);
}

inline auto mosaic_edge(const Lattice_point lattice, const Mosaic_ranked nearest, const metal_voronoi_parameters cells, const uint field) -> float3 {
    const float2 center = nearest.first.site;
    const auto bisector = [&](const float2 site) {
        const float2 heading = safe_normalize(site - center);
        return float3(heading, metal::any(heading != 0.0F) ? metal::dot(0.5F * (center + site) - lattice.local.xy, heading) : INFINITY);
    };
    const float3 runner = bisector(nearest.second.site);
    const auto euclidean = [&] {
        const float distance = metal::sqrt(nearest.first.value);
        const auto closest = [&](const float3 held, const float4 offset) {
            const float reach = distance + 2.0F * held.z;
            const auto refined = [&] {
                const float3 edge = bisector(cell_site(lattice.cell, offset, 2, cells.randomness, field).xy);
                return edge.z < held.z ? edge : held;
            };
            return mosaic_cell_bound(lattice.local.xy, offset.xy, cells.randomness) < reach * reach ? refined() : held;
        };
        return lattice_fold<7>(runner, 2, closest, [](const float3 edge) { return edge; });
    };
    return cells.exponent == 2.0F && cells.randomness > 0.0F ? euclidean() : runner;
}

inline auto glyph_sampled(metal::texture2d<float, metal::access::read> atlas, const uint2 glyph, const uint side, const float2 local) -> float {
    const uint2 origin = glyph * side;
    const auto filtered = [&] {
        constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
        const float2 point = metal::clamp(local - 0.5F, 0.0F, float(side - 1U));
        const uint2 base = metal::min(uint2(point), side - 2U);
        const float2 weight = point - float2(base);
        const int2 at = int2(origin + base);
        const auto [upper_left, upper_right] = atlas.block_read<2, 1>(edge, at);
        const auto [lower_left, lower_right] = atlas.block_read<2, 1>(edge, at, int2(0, 1));
        const float2 rows = metal::mix(float2(upper_left.a, lower_left.a), float2(upper_right.a, lower_right.a), weight.x);
        return metal::mix(rows.x, rows.y, weight.y);
    };
    return side > 1U ? filtered() : atlas.read(origin).a;
}

inline auto mean_color(const float4 stored) -> float4 { return stored.a <= 0.0F ? float4(0.0F) : stored.a < 1.0F ? stored : premultiply(stored); }

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void cell_means(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]]) {
    const uint2 position = grid_position();
    const uint2 pixels = texture_extent(input);
    const uint2 cells = texture_extent(output);
    const uint2 low = position * pixels;
    const uint2 high = low + pixels;
    const uint2 first = low / cells;
    const uint2 end = (high - 1U) / cells + 1U;
    const float2 inverse = 1.0F / float2(pixels);
    const auto share = [&](const uint at, const uint axis) { return float(metal::min((at + 1U) * cells[axis], high[axis]) - metal::max(at * cells[axis], low[axis])) * inverse[axis]; };
    const auto row = [&](const uint y, const float4 sum) __attribute__((always_inline)) {
        const auto column = [&](const uint x, const float4 held) { return metal::fma(mean_color(input.read(uint2(x, y))), float4(share(x, 0U)), held); };
        return sum + fold(first.x, end.x, 1U, float4(0.0F), column) * share(y, 1U);
    };
    output.write(fold(first.y, end.y, 1U, float4(0.0F), row), position);
}

[[kernel]] void mosaic_cells(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> means [[texture(2)]],
    metal::texture2d<float, metal::access::read> grout [[texture(3)]],
    constant Mosaic_finish& finish [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 grid = float2(texture_extent(means));
    const float2 period = float2(texture_extent(output)) / grid;
    const float2 point = (float2(position) + 0.5F) / period;
    const float2 local = metal::fract(point) - 0.5F;
    const float2 edge = (0.5F - metal::abs(local)) * period;
    const float2 normal = metal::select(float2(0.0F, metal::sign(local.y)), float2(metal::sign(local.x), 0.0F), bool2(edge.x < edge.y));
    const uint2 cell = metal::min(uint2(point), texture_extent(means) - 1U);
    output.write(tiled_color(input.read(position), means.read(cell), grout.read(uint2(0U)), metal::min(edge.x, edge.y), normal, finish), position);
}

[[kernel]] void mosaic_site_means(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> reference [[texture(1)]],
    metal::texture2d<float, metal::access::read> fine [[texture(2)]],
    constant Mosaic_sites& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 pixels = float2(texture_extent(reference));
    const float2 fine_size = float2(texture_extent(fine));
    const metal_voronoi_parameters voronoi = parameters.cells.voronoi;
    const Mosaic_frame frame{parameters.pitch / pixels, 0.5F * (1.0F - voronoi.randomness)};
    const int2 cell = frame.origin() + int2(position);
    const uint field = seeded(parameters.seed);
    const float2 site = float2(cell) + cell_site(int4(cell, 0, 0), float4(0.0F), 2, voronoi.randomness, field).xy;
    const float reach = voronoi.randomness == 0.0F ? 0.5F : voronoi.exponent == 2.0F ? (1.0F + voronoi.randomness) / M_SQRT2_F : 2.0F;
    const float2 low = metal::max(frame.uv(site - reach), 0.0F);
    const float2 high = metal::min(frame.uv(site + reach), 1.0F);
    const uint2 samples = uint2(metal::clamp(metal::ceil((high - low) * fine_size), 1.0F, 10.0F));
    const float2 step = (high - low) / float2(samples);
    const auto read_fine = [&](const float2 uv)
                               __attribute__((always_inline)) {
        constexpr auto wrap = metal_wrap_mode_code_clamp;
        return bilinear(fine, metal::saturate(uv) * fine_size, wrap, wrap, float2(0.0F), [](const float4 value) { return mean_color(value); });
    };
    const auto sample = [&](const uint2 tap, const metal::float2x4 held) {
        const float2 uv = metal::fma(float2(tap) + 0.5F, step, low);
        const float2 query = (uv - 0.5F) / frame.scale - frame.center;
        const bool inside = voronoi.randomness == 0.0F || metal::all(mosaic_ranked(lattice_split(Noise_point(query)), voronoi, field).first.cell == cell);
        return inside ? metal::float2x4(held[0] + read_fine(uv), held[1] + 1.0F) : held;
    };
    const auto average = [&] {
        const auto mean = fold_grid(samples, metal::float2x4(0.0F), sample);
        return mean[1].x > 0.0F ? mean[0] / mean[1].x : read_fine(frame.uv(site));
    };
    output.write(metal::all(high > low) ? average() : read_fine(frame.uv(site)), position);
}

[[kernel]] void mosaic_sites(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> means [[texture(2)]],
    metal::texture2d<float, metal::access::read> grout [[texture(3)]],
    constant Mosaic_sites& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 pixels = float2(texture_extent(output));
    const float2 point = pixel_offset(position, pixels) / parameters.pitch;
    const uint field = seeded(parameters.seed);
    const metal_noise_source_parameters cells = parameters.cells;
    const bool plain = cells.basis == metal_noise_basis_code_voronoi && cells.dimensions == 2 && cells.octaves.detail == 0.0F && cells.distortion == 0.0F && cells.voronoi.smoothness == 0.0F
                       && cells.voronoi.feature == metal_voronoi_feature_code_f1;
    const auto color_at = [&](const float2 site, const bool fallback = false) {
        const float2 uv = metal::saturate(site * parameters.pitch / pixels + 0.5F);
        constexpr metal_wrap_mode_code clamp = metal_wrap_mode_code_clamp;
        return fallback ? bilinear(input, uv * pixels, clamp, clamp) : bilinear(means, uv * float2(texture_extent(means)), clamp, clamp);
    };
    const auto tile = [&](const float4 mean, const float distance = INFINITY, const float2 normal = float2(0.0F)) {
        return tiled_color(input.read(position), mean, grout.read(uint2(0U)), distance, normal, parameters.finish);
    };
    const auto cellular = [&] {
        const Mosaic_frame frame{parameters.pitch / pixels, 0.5F * (1.0F - cells.voronoi.randomness)};
        const Lattice_point lattice = lattice_split(Noise_point(point - frame.center));
        const Mosaic_ranked hit = mosaic_ranked(lattice, cells.voronoi, field);
        const bool edged = parameters.finish.grout > 0.0F || parameters.finish.bevel > 0.0F;
        const float3 edge = edged ? mosaic_edge(lattice, hit, cells.voronoi, field) : float3(0.0F, 0.0F, INFINITY);
        const uint2 slot = uint2(hit.first.cell - frame.origin());
        const float2 site = lattice.origin.xy + hit.first.site + frame.center;
        const bool assigned = parameters.pitch >= 1.0F;
        const float4 mean = assigned && metal::all(slot < texture_extent(means)) ? means.read(slot) : color_at(site, assigned);
        return tile(mean, metal::max(0.0F, edge.z) * parameters.pitch, edge.xy);
    };
    output.write(plain ? cellular() : tile(color_at(basis_sample(cells, float4(point, 0.0F, 0.0F), field).site.xy)), position);
}

[[kernel]] void halftone_plates(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> inks [[texture(2)]],
    constant Halftone_plates& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 source = input.read(position);
    const float4 color = unpremultiply_translucent(source);
    const float2 point = pixel_offset(position, float2(texture_extent(output)));
    const float4 stock = inks.get_width() > 1U ? inks.read(uint2(1U, 0U)) : float4(0.0F);
    const float3 paper = inks.get_width() > 1U ? metal::mix(color.rgb, stock.rgb, stock.a) : color.rgb;
    const float3 printed = halftone_applied(color.rgb, point, inks.read(uint2(0U)).rgb, paper, parameters);
    output.write(color.a == 0.0F ? source : premultiply_translucent(float4(printed, color.a)), position);
}

[[kernel]] void glyph_ranks(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> means [[texture(1)]]) {
    const uint2 position = grid_position();
    const uint2 cell = uint2(position.x % means.get_width(), position.x / means.get_width());
    const auto ink_of = [=](const uint glyph) {
        const float ink = table_entry(means, glyph).a;
        return metal::isnan(ink) ? -INFINITY : ink;
    };
    const auto ranked = [&, ink = ink_of(position.x)](const uint other, const uint rank) {
        const float held = ink_of(other);
        return rank + uint(other < position.x ? held <= ink : held < ink);
    };
    output.write(float4(float2(cell), 0.0F, 1.0F), uint2(fold(0U, output.get_width(), 1U, 0U, ranked), 0U));
}

[[kernel]] void glyph_alignment(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> means [[texture(1)]], constant Glyph_alignment& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 cell = int2(position);
    const auto level = [&](const int2 at) { return metal::dot(float3(parameters.luminance), unpremultiply(clamped(means, cell + at)).rgb); };
    const float2 gradient = float2(level(int2(1, 0)) - level(int2(-1, 0)), level(int2(0, 1)) - level(int2(0, -1)));
    const float2 cardinal = float2(gradient.y, -gradient.x);
    const float2 tangent = cardinal.x < 0.0F ? -cardinal : cardinal;
    const float angle = metal::any(gradient != 0.0F) ? metal::precise::atan2(tangent.y, tangent.x) * parameters.follow : 0.0F;
    output.write(float4(bearing(angle), 0.0F, 1.0F), position);
}

[[kernel]] void glyph_tiles(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> atlas [[texture(2)]],
    metal::texture2d<float, metal::access::read> means [[texture(3)]],
    metal::texture2d<float, metal::access::read> ranks [[texture(4)]],
    metal::texture2d<float, metal::access::read> colors [[texture(5)]],
    constant Glyph_tiles& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 pixels = texture_extent(output);
    const uint2 center = (2U * position + 1U) * texture_extent(means);
    const uint2 cell = center / (2U * pixels);
    const uint field = seeded(parameters.seed);
    const int4 key = int4(int2(cell), 0, 0);
    const float4 gray = unit_draws(key, branch(field, 0U));
    const float3 mean = unpremultiply(means.read(cell)).rgb;
    const float level = metal::saturate(metal::saturate(metal::dot(float3(parameters.luminance), mean)) + parameters.jitter * (gray.x - 0.5F));
    const uint2 glyph = uint2(ranks.read(uint2(metal::min(uint(level * float(ranks.get_width())), ranks.get_width() - 1U), 0U)).xy);
    const float2 cell_size = float2(pixels) / float2(texture_extent(means));
    const float pitch = metal::max(cell_size.x, cell_size.y);
    const float2 within = (float2(center % (2U * pixels)) / float2(2U * pixels) - 0.5F) * cell_size / pitch;
    const float2 rotation = metal::is_null_texture(parameters.alignment) ? float2(1.0F, 0.0F) : parameters.alignment.read(cell).xy;
    const metal::float2x2 frame(rotation * float2(1.0F, -1.0F), rotation.yx);
    const float side = float(parameters.side);
    const float2 local = (frame * within + 0.5F) * side;
    const auto cover = [&](const float2 tap) { return metal::all(tap >= 0.0F && tap < side) ? glyph_sampled(atlas, glyph, parameters.side, tap) : 0.0F; };
    const float stretch = side / pitch;
    const auto filtered = [&] {
        const float separation = metal::saturate(stretch - 1.0F) * stretch / (2.0F * metal::sqrt(3.0F));
        const float2 across = frame[0] * separation;
        const float2 down = frame[1] * separation;
        return 0.25F * (cover(local - across - down) + cover(local + across - down) + cover(local - across + down) + cover(local + across + down));
    };
    const float glyph_coverage = stretch > 1.0F ? filtered() : cover(local);
    const auto text = [&]() -> float3 {
        switch (parameters.coloring) {
        case glyph_coloring_code_input:
            return mean;
        case glyph_coloring_code_text:
            return colors.read(uint2(0U)).rgb;
        case glyph_coloring_code_per_cell:
            return metal::mix(float3(gray.y), unit_draws(key, branch(field, 1U)).xyz, parameters.saturation);
        }
    };
    const float4 source = input.read(position);
    const float4 under = colors.read(uint2(1U, 0U));
    const float4 over = colors.read(uint2(0U));
    const float3 background = metal::mix(unpremultiply_translucent(source).rgb, under.rgb, under.a);
    const float3 printed = metal::mix(background, text(), glyph_coverage * over.a);
    output.write(source.a == 0.0F ? source : premultiply_translucent(float4(printed, source.a)), position);
}
