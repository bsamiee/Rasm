#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/imaging/procedural/cells.h"
#include "graphics/shading/cells.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"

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

inline auto mean_color(const float4 stored) -> float4 { return stored.a > 0.0F ? float4(stored.rgb, metal::saturate(stored.a)) : float4(0.0F); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
        const auto column = [&](const uint index, const float4 held) {
            const uint x = first.x + index;
            return metal::fma(mean_color(input.read(uint2(x, y))), float4(share(x, 0U)), held);
        };
        return sum + fold(Steps<grid_longest_side>(end.x - first.x), float4(0.0F), column) * share(y, 1U);
    };
    output.write(fold(Steps<grid_longest_side>(end.y - first.y), float4(0.0F), [&](const uint index, const float4 sum) { return row(first.y + index, sum); }), position);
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
    const Cells<> cells{{voronoi.exponent}, voronoi.randomness, 0.0F};
    const auto found = [&, field = seeded(parameters.seed)](const float2 at) { return cells(placed(at).branched(field)); };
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

        const Tile hit = at_rank({float4(point, 0.0F, 0.0F), cells.dimensions}, step, [&](const auto place) {
            const auto stray = gradient_noise(branch(field, 0U)).vector(cells.distortion);
            const auto at = (cells.distortion != 0.0F ? place.moved(place.at + stray(place)) : place).branched(field);
            const auto found = Cells<>{{euclidean ? 2.0F : voronoi.exponent}, voronoi.randomness, 0.0F}(at);
            const auto border = [&] {
                const auto wall = found.lifted(found.nearest_wall().gap);
                const float2 gradient = float2(wall.slope[0], wall.slope[1]) * pixel;
                const float slope = metal::length(gradient);
                return slope > 0.0F ? float3(wall.value, -gradient) / slope : interior;
            };
            const auto site = [&] { return voronoi_sample({lanes_of<4, float>([&](const int axis) { return axis < cells.dimensions ? at.at[axis % decltype(at)::lanes].value : 0.0F; }), cells.dimensions}, cells.octaves, voronoi, field, step).site.xy; };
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

[[kernel]] void halftone_plates(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> inks [[texture(2)]],
    constant Halftone_plates& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 source = input.read(position);
    const float4 color = unpremultiply_translucent(source);
    const float2 point = pixel_offset(position, float2(texture_extent(output)));
    const auto stocked = [&] {
        const float4 stock = inks.read(uint2(1U, 0U));
        return metal::mix(color.rgb, stock.rgb, stock.a);
    };
    const float3 paper = inks.get_width() > 1U ? stocked() : color.rgb;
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
    output.write(float4(float2(cell), 0.0F, 1.0F), uint2(fold(Steps<grid_longest_side>(output.get_width()), 0U, ranked), 0U));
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
