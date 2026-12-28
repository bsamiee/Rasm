#include <metal_stdlib>

#include "glyphs.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Glyph_parts {
    static constexpr constant uint most = uint(imaging_glyph_areas) * uint(imaging_glyph_areas);
    static constexpr constant uint most_rows = most / 4U;
    uint side;
    float2 shown;

    explicit Glyph_parts(const imaging_glyph_page page)
        : side(metal::clamp(page.areas, 1U, uint(imaging_glyph_areas))), shown(float2(page.cell) / metal::max(page.cell.x, page.cell.y)) {}

    auto count() const -> uint { return side * side; }

    auto rows() const -> uint { return (count() + 3U) / 4U; }

    auto held(const uint row) const -> float4 { return float4(4U * row + uint4(0U, 1U, 2U, 3U) < count()); }

    auto middle(const uint part) const -> float2 { return (float2(uint2(part % side, part / side)) + 0.5F) / float(side) - 0.5F; }

    auto turned(const uint part, const float2 heading) const -> float2 { return rotation(heading) * (shown * middle(part)) / shown; }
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

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void glyph_inks(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> means [[texture(1)]]) {
    const uint2 position = grid_position();
    const uint2 cell = uint2(position.x % means.get_width(), position.x / means.get_width());
    const float ink = means.read(cell).a;
    output.write(float4(metal::isnan(ink) ? -INFINITY : ink, float2(cell), 1.0F), position);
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
    const uint2 glyph = uint2(ranks.read(uint2(metal::min(uint(level * float(ranks.get_width())), ranks.get_width() - 1U), 0U)).yz);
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
    const float3 background = metal::mix(unpremultiply(source).rgb, under.rgb, under.a);
    const float3 printed = metal::mix(background, text(), glyph_coverage * over.a);
    output.write(source.a == 0.0F ? source : associated(float4(printed, source.a)), position);
}

// --- [CHARACTERS]

[[kernel]] void imaging_glyph_shapes(
    metal::texture2d<float, metal::access::write> shapes [[texture(0)]], metal::texture2d<float, metal::access::read> sheet [[texture(1)]], constant imaging_glyph_page& page [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Glyph_parts parts(page);
    const uint tiles = metal::max(sheet.get_width() / page.side, 1U);
    const uint2 corner = page.side * uint2(position.x % tiles, position.x / tiles);
    const float2 span = float(page.side) * parts.shown / float(parts.side);
    const auto ink = [&](const uint lane) {
        const uint part = 4U * position.y + lane;
        const auto covered = [&] {
            const float2 low = metal::max(float(page.side) * (0.5F + parts.shown * parts.middle(part)) - 0.5F * span, 0.0F);
            const uint2 first = uint2(low);
            const uint2 last = metal::min(uint2(metal::ceil(low + span)), page.side);
            const uint2 texels = last - first;
            const float sum = fold(Steps<uint(imaging_glyph_side) * uint(imaging_glyph_side)>(texels.x * texels.y), 0.0F, [&](const uint index, const float held) {
                const uint2 step(index % texels.x, index / texels.x);
                const float2 at = float2(first + step);
                const float2 share = metal::saturate(metal::min(low + span, at + 1.0F) - metal::max(low, at));
                const float stored = sheet.read(corner + first + step).a;
                return present(stored) ? metal::fma(share.x * share.y, stored, held) : held;
            });
            return sum / (span.x * span.y);
        };
        return part < parts.count() ? covered() : 0.0F;
    };
    shapes.write(float4(ink(0U), ink(1U), ink(2U), ink(3U)), position);
}

[[kernel]] void imaging_glyph_ranks(
    metal::texture2d<float, metal::access::write> tones [[texture(0)]], metal::texture2d<float, metal::access::read> shapes [[texture(1)]], constant imaging_glyph_page& page [[buffer(0)]]) {
    const uint glyph = grid_position().x;
    const Glyph_parts parts(page);
    const auto ink = [&](const uint at) {
        return fold(Steps<Glyph_parts::most_rows>(parts.rows()), 0.0F, [&](const uint row, const float held) { return held + metal::dot(shapes.read(uint2(at, row)), float4(1.0F)); })
               / float(parts.count());
    };
    const float own = ink(glyph);
    const uint rank = fold(Steps<grid_longest_side>(page.count), 0U, [&](const uint other, const uint held) {
        const float beside = ink(other);
        return held + uint(beside < own || (beside == own && other < glyph));
    });
    tones.write(float4(own, float(glyph), 0.0F, 0.0F), uint2(rank, 0U));
}

// --- [PAGE]

[[kernel]] void imaging_glyph_choices(metal::texture2d<float, metal::access::write> choices [[texture(0)]],
    metal::texture2d<float, metal::access::write> inks [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    metal::texture2d<float, metal::access::read> shapes [[texture(3)]],
    metal::texture2d<float, metal::access::read> tones [[texture(4)]],
    constant imaging_glyph_page& settings [[buffer(0)]]) {
    struct Search {
        uint2 left;
        float cost;
        uint glyph;
    };

    const uint2 cell = grid_position();
    const imaging_glyph_page page = settings;
    const Glyph_parts parts(page);
    const float3 luminance(page.luminance);
    const float4 text(page.text);
    const float4 paper(page.paper);
    const uint field = seeded(page.seed);
    const int4 key = int4(int2(cell), 0, 0);
    const float4 gray = unit_draws(key, branch(field, 0U));

    // --- [DIRECTION]

    const float2 middle = shading::sample_position(cell);
    const auto light = [&](const float4 color) { return metal::dot(luminance, unpremultiply(color).rgb); };
    const auto seen = [&](const float2 offset) { return bilinear(picture, float(parts.side) * (middle + offset)); };
    const auto turned = [&] {
        const float2 gradient = central_difference([&](const float2 offset) { return light(seen(offset)); }, float2(0.0F), parts.side > 1U ? 0.5F : 1.0F);
        const float2 course = float2(gradient.y, -gradient.x);
        const float2 tangent = course.x < 0.0F ? -course : course;
        return metal::any(gradient != 0.0F) ? bearing(page.follow * metal::precise::atan2(tangent.y, tangent.x)) : float2(1.0F, 0.0F);
    };
    const float2 heading = page.follow > 0.0F ? turned() : float2(1.0F, 0.0F);

    // --- [TONE]

    metal::array<float4, Glyph_parts::most> colors{};
    const float4 sum = fold(Steps<Glyph_parts::most>(parts.count()), float4(0.0F), [&](const uint part, const float4 held) {
        colors[part] = seen(parts.turned(part, heading));
        return held + colors[part];
    });
    const float3 mean = unpremultiply(sum).rgb;
    const float beneath = metal::mix(0.5F, metal::dot(luminance, paper.rgb), paper.a);
    const bool darkens = page.coloring == glyph_coloring_code_text && metal::dot(luminance, text.rgb) < beneath;
    const auto toned = [&](const float level) { return darkens ? 1.0F - metal::saturate(level) : metal::saturate(level); };
    const float tone = toned(metal::dot(luminance, mean));
    const float level = metal::saturate(tone + page.jitter * (gray.x - 0.5F));
    const float least = tones.read(uint2(0U)).x;
    const float range = tones.read(uint2(page.count - 1U, 0U)).x - least;
    const float even = tones.read(uint2(metal::min(uint(level * float(page.count)), page.count - 1U), 0U)).x;
    const float wanted = metal::mix(least + level * range, even, page.evenness);

    // --- [CHOICE]

    metal::array<float4, Glyph_parts::most_rows> forms{};
    each(Steps<Glyph_parts::most>(parts.count()), [&](const uint part) {
        const float4 color = colors[part];
        forms[part / 4U][part % 4U] = color.a > 0.0F ? toned(light(color)) - tone : 0.0F;
    });
    const float relief = metal::sqrt(fold(Steps<Glyph_parts::most_rows>(parts.rows()), 0.0F, [&](const uint row, const float held) { return held + metal::length_squared(forms[row]); }));
    const auto unlike = [&](const uint glyph, const float ink) {
        const float2 products = fold(Steps<Glyph_parts::most_rows>(parts.rows()), float2(0.0F), [&](const uint row, const float2 held) {
            const float4 form = parts.held(row) * (shapes.read(uint2(glyph, row)) - ink);
            return held + float2(metal::dot(form, forms[row]), metal::length_squared(form));
        });
        return (relief - safe_div(products.x, metal::sqrt(products.y))) / float(parts.side);
    };
    const uint above = partition_point(0U, page.count, [&](const uint rank) { return tones.read(uint2(rank, 0U)).x < wanted; });
    const auto compared = [&](const uint, const Search held) {
        const float2 lighter = held.left.x > 0U ? tones.read(uint2(held.left.x - 1U, 0U)).xy : float2(-INFINITY, 0.0F);
        const float2 heavier = held.left.y > 0U ? tones.read(uint2(page.count - held.left.y, 0U)).xy : float2(INFINITY, 0.0F);
        const bool descends = wanted - lighter.x < heavier.x - wanted;
        const float2 next = descends ? lighter : heavier;
        const float missed = safe_div(next.x - wanted, range);
        const float toneless = missed * missed;
        const auto tried = [&] {
            const uint2 left = held.left - uint2(uint(descends), uint(!descends));
            const float cost = page.shaping > 0.0F ? toneless + page.shaping * unlike(uint(next.y), next.x) : toneless;
            return cost < held.cost ? Search{left, cost, uint(next.y)} : Search{left, held.cost, held.glyph};
        };
        return toneless < held.cost ? tried() : Search{uint2(0U), held.cost, held.glyph};
    };
    const Search best = fold(Steps<grid_longest_side>(page.count), Search{uint2(above, page.count - above), INFINITY, 0U}, compared, [](const Search held) { return metal::any(held.left > 0U); });

    // --- [INK]

    const auto colored = [&]() -> float3 {
        switch (page.coloring) {
        case glyph_coloring_code_input:
            return mean;
        case glyph_coloring_code_text:
            return text.rgb;
        case glyph_coloring_code_per_cell:
            return metal::mix(float3(gray.y), unit_draws(key, branch(field, 1U)).xyz, page.saturation);
        }
    };
    choices.write(float4(float(best.glyph), heading, 1.0F), cell);
    inks.write(float4(colored(), text.a), cell);
}

[[kernel]] void imaging_glyph_tiles(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> sheet [[texture(2)]],
    metal::texture2d<float, metal::access::read> choices [[texture(3)]],
    metal::texture2d<float, metal::access::read> inks [[texture(4)]],
    constant imaging_glyph_page& page [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 pixels(page.width, page.height);
    const uint2 cells = texture_extent(choices);
    const float4 source = picture.read(position);
    const auto printed = [&] {
        const uint2 center = (2U * (position + uint2(page.origin.x, page.origin.y)) + 1U) * cells;
        const uint2 cell = center / (2U * pixels);
        const float4 choice = choices.read(cell);
        const uint tiles = metal::max(sheet.get_width() / page.side, 1U);
        const uint number = uint(choice.x);
        const uint2 glyph(number % tiles, number / tiles);
        const float2 cell_size = float2(pixels) / float2(cells);
        const float pitch = metal::max(cell_size.x, cell_size.y);
        const float2 within = (float2(center % (2U * pixels)) / float2(2U * pixels) - 0.5F) * cell_size / pitch;
        const metal::float2x2 frame = metal::transpose(rotation(choice.yz));
        const float side = float(page.side);
        const float2 local = (frame * within + 0.5F) * side;
        const auto cover = [&](const float2 tap) { return metal::all(tap >= 0.0F && tap < side) ? glyph_sampled(sheet, glyph, page.side, tap) : 0.0F; };
        const float stretch = side / pitch;
        const auto filtered = [&] {
            const float separation = metal::saturate(stretch - 1.0F) * stretch / (2.0F * metal::sqrt(3.0F));
            const float2 across = frame[0] * separation;
            const float2 down = frame[1] * separation;
            return 0.25F * (cover(local - across - down) + cover(local + across - down) + cover(local - across + down) + cover(local + across + down));
        };
        const float4 ink = inks.read(cell);
        const float4 paper = page.paper;
        const float3 beneath = metal::mix(unpremultiply(source).rgb, paper.rgb, paper.a);
        return associated(float4(metal::mix(beneath, ink.rgb, ink.a * (stretch > 1.0F ? filtered() : cover(local))), source.a));
    };
    output.write(source.a > 0.0F ? printed() : source, position);
}
