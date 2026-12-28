#include <metal_stdlib>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/print/sheet_light.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "mosaics.h"
#include "sites.hpp"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Cut {
    float distance;
    float2 slope;

    auto nearer(const Cut other) const -> Cut { return other.distance < distance ? other : *this; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto whole_extent(constant imaging_mosaic& mosaic) -> float2 { return float2(uint2(mosaic.whole.x, mosaic.whole.y)); }

inline auto whole_side(constant imaging_mosaic& mosaic) -> float { return float(metal::min(mosaic.whole.x, mosaic.whole.y)); }

inline auto whole_point(constant imaging_mosaic& mosaic, const uint2 position) -> float2 { return shading::sample_position(position + uint2(mosaic.origin.x, mosaic.origin.y)); }

inline auto contour_cut(const Contours contours, const float2 point) -> Cut {
    const auto measured = [&] {
        const Contours::Line line = contours.nearest(point / contours.scale);
        return Cut{line.distance() * contours.scale.x, metal::copysign(1.0F, line.way.x) * line.across};
    };
    return contours.bound() ? measured() : Cut{INFINITY, float2(0.0F)};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [ARRANGEMENTS]

[[kernel]] void imaging_mosaic_lattice(
    metal::texture2d<uint, metal::access::write> pieces [[texture(0)]], metal::texture2d<float, metal::access::write> edges [[texture(1)]], constant imaging_mosaic& mosaic [[buffer(0)]]) {
    struct Cell {
        int2 at;
        Cut cut;
    };

    const uint2 position = grid_position();
    const uint2 count(mosaic.texels.x, mosaic.texels.y);
    const float2 rate = float2(count) / whole_extent(mosaic);
    const float2 point = whole_point(mosaic, position) * rate;
    const imaging_mosaic_cuts cuts = mosaic.cuts;
    const auto regular = [&] {
        const float2 local = metal::fract(point) - 0.5F;
        const float2 left = (0.5F - metal::abs(local)) / rate;
        const float2 inward = -metal::copysign(float2(1.0F), local);
        return Cell{int2(metal::floor(point)), left.x < left.y ? Cut{left.x, float2(inward.x, 0.0F)} : Cut{left.y, float2(0.0F, inward.y)}};
    };
    const auto scattered = [&] {
        const uint field = seeded(cuts.seed);
        const auto place = placed(point, metal::float2x2(float2(rate.x, 0.0F), float2(0.0F, rate.y)));
        const auto stray = perlin_noise(branch(field, 0U)).vector(cuts.wander);
        const auto at = (cuts.wander > 0.0F ? place.moved(place.at + stray(place)) : place).branched(field);
        const auto found = Cells<Minkowski_norm>{{cuts.exponent}, cuts.scatter, 0.0F}(at);
        const auto wall = found.lifted(found.nearest_wall().gap);
        const float2 climb = wall.slope * rate;
        const float steepness = metal::length(climb);
        return Cell{found.first.cell, steepness > 0.0F ? Cut{wall.value / steepness, climb / steepness} : Cut{0.0F, float2(0.0F)}};
    };
    const Cell cell = cuts.scatter > 0.0F || cuts.wander > 0.0F ? scattered() : regular();
    const uint2 table = count + 2U * uint(imaging_mosaic_margin);
    const uint2 slot = uint2(cell.at + int(imaging_mosaic_margin));
    const float2 side = 1.0F / rate;
    const uint number = metal::all(slot < table) ? 1U + slot.y * table.x + slot.x : 0U;
    Mosaic_piece{number, cell.cut.distance, Mosaic_piece::visibility(metal::min(side.x, side.y)) * cell.cut.slope, 0.0F}.write(pieces, edges, position);
}

[[kernel]] void imaging_mosaic_points(metal::texture2d<uint, metal::access::write> numbers [[texture(0)]],
    metal::texture2d<float, metal::access::write> places [[texture(1)]],
    metal::texture2d<float, metal::access::read> points [[texture(2)]],
    constant Site_layout& layout [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Site_table table(uint2(layout.columns, layout.rows), layout.extent);
    const float2 point = points.read(position).xy;
    const bool stands = present(point) && metal::all(point >= 0.0F && point < table.extent);
    numbers.write(uint4(stands ? table.number(metal::min(table.cell(point), table.texels - 1)) : 0U), position);
    places.write(float4(point / table.scale, 1.0F, 1.0F), position);
}

[[kernel]] void imaging_mosaic_settled(metal::texture2d<uint, metal::access::write> settled [[texture(0)]],
    metal::texture2d<uint, metal::access::read> sites [[texture(1)]],
    metal::texture2d<float> form [[texture(2)]],
    const device Numbered_sum* sums [[buffer(0)]],
    constant imaging_mosaic& mosaic [[buffer(1)]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr float trusted = 0.05F;
    const uint2 position = grid_position();
    const Site_table table(texture_extent(settled), whole_extent(mosaic));
    const float4 room = sums[table.number(int2(position)) - 1U].total();
    const float2 center = table.scale * safe_div(room.xy, float2(room.z));
    const bool started = !metal::is_null_texture(sites);
    const auto pointed = [&] {
        const float2 half_extent = 0.5F * whole_side(mosaic) * mosaic.size * float2(mosaic.proportion, 1.0F);
        return Laid_site{center, room.z > 0.0F ? half_extent : float2(0.0F), bearing(mosaic.course.hand), pcg(uint3(position, 1U)).x >> 16U};
    };
    const Laid_site own = started ? table.read(sites, position) : pointed();
    const auto moved = [&] {
        const float2 home = table.middle(int2(position));
        const float2 drift = metal::max(1.5F * table.scale, 0.5F * metal::min(own.half_extent.x, own.half_extent.y));
        const float2 middle = metal::clamp(metal::mix(own.middle, center, mosaic.fitting.settled), home - drift, home + drift);
        const float growth = metal::sqrt(room.w * table.scale.x * table.scale.y / (4.0F * own.half_extent.x * own.half_extent.y));
        return Laid_site{middle, metal::mix(1.0F, growth, mosaic.fitting.fitted) * own.half_extent, own.along, own.key};
    };
    const bool inside = own.laid() && metal::all(own.middle >= 0.0F && own.middle <= table.extent);
    const Laid_site stood = started && inside && room.z > 0.0F ? moved() : own;
    const Orientation course = metal::is_null_texture(form) || !inside ? Orientation{own.along, 0.0F} : Orientation::of(form.sample(linear, stood.middle / table.extent).xyz);
    settled.write(table.stored({stood.middle, stood.half_extent, course.coherence > trusted ? course.along : own.along, stood.key}), position);
}

[[kernel]] void imaging_mosaic_tesserae(metal::texture2d<uint, metal::access::write> pieces [[texture(0)]],
    metal::texture2d<float, metal::access::write> edges [[texture(1)]],
    metal::texture2d<uint, metal::access::read> sites [[texture(2)]],
    metal::texture2d<uint, metal::access::read> owners [[texture(3)]],
    metal::texture2d<float, metal::access::read> lines [[texture(4)]],
    constant imaging_mosaic& mosaic [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Site_table table(texture_extent(sites), whole_extent(mosaic));
    const Contours contours = Contours::over(lines, table.extent);
    const float2 point = whole_point(mosaic, position);
    const uint nearest = table.nearest(sites, contours, point, 1, [&](const int2 at) { return owners.read(uint2(at)).x; });
    const auto cut = [&] {
        constexpr uint sides = 4U;
        constexpr uint taps = 4U;
        constexpr float beyond = 1.4F;
        const Laid_site own = table.read(sites, nearest);
        const float2 from = point - own.middle;
        const Cut walls = fold(Steps<sides * taps>(), contour_cut(contours, point), [&](const uint index, const Cut held) {
            const uint side = index / taps;
            const float place = 0.8F * float(index % taps) - 1.2F;
            const float out = (side & 1U) != 0U ? beyond : -beyond;
            const float2 tap = own.middle + own.turned((side < 2U ? float2(out, place) : float2(place, out)) * own.half_extent);
            const uint number = clamped(owners, table.cell(tap)).x;
            const auto met = [&] {
                const Laid_site other = table.read(sites, number);
                const float2 toward = other.middle - own.middle;
                const float ahead = own.apart(toward);
                const float behind = other.apart(toward);
                const float2 normal = safe_normalize(own.side_facing(toward) - other.side_facing(-toward));
                const Cut wall{metal::max(metal::dot(normal, behind / (ahead + behind) * toward - from), 0.0F), -normal};
                return wall.distance < held.distance && !contours.part(own.middle, other.middle) ? wall : held;
            };
            return number != 0U && number != nearest ? met() : held;
        });
        const float2 local = own.framed(from);
        const float2 left = (1.0F + mosaic.fitting.slack) * own.half_extent - metal::abs(local);
        const float2 inward = -metal::copysign(float2(1.0F), local);
        const Cut kept = walls.nearer(left.x < left.y ? Cut{left.x, own.turned(float2(inward.x, 0.0F))} : Cut{left.y, own.turned(float2(0.0F, inward.y))});
        const float seen = Mosaic_piece::visibility(2.0F * metal::min(own.half_extent.x, own.half_extent.y));
        return Mosaic_piece{nearest, kept.distance, seen * kept.slope, 2.0F * metal::max(-kept.distance, 0.0F)};
    };
    (nearest != 0U ? cut() : Mosaic_piece{}).write(pieces, edges, position);
}

// --- [DRAWINGS]

[[kernel]] void imaging_mosaic_borders(
    metal::texture2d<float, metal::access::write> mask [[texture(0)]], metal::texture2d<uint, metal::access::read> numbers [[texture(1)]], constant imaging_mosaic& mosaic [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 extent = int2(texture_extent(numbers));
    const uint own = numbers.read(position).x;
    const auto continued = [](const uint repeats) { return repeats != 0U ? metal_wrap_mode_code_periodic : metal_wrap_mode_code_clamp; };
    const auto meets = [&](const int2 step) {
        const int2 at = int2(position) + step;
        const uint other = numbers.read(uint2(int2(wrapped_index(continued(mosaic.leading.across), at.x, extent.x), wrapped_index(continued(mosaic.leading.down), at.y, extent.y)))).x;
        return other != 0U && other != own;
    };
    const bool marked = own == 0U || meets(int2(-1, 0)) || meets(int2(1, 0)) || meets(int2(0, -1)) || meets(int2(0, 1));
    mask.write(float4(float(marked)), position);
}

[[kernel]] void imaging_mosaic_drawing(metal::texture2d<uint, metal::access::write> pieces [[texture(0)]],
    metal::texture2d<float, metal::access::write> edges [[texture(1)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(2)]],
    metal::texture2d<float, metal::access::read> sites [[texture(3)]],
    metal::texture2d<float, metal::access::read> field [[texture(4)]],
    constant imaging_mosaic& mosaic [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int4 nearest = labeled_sites(sites.read(position));
    const float3 held = field.read(position).xyz;
    const auto numbered = [&](const int2 site) { return site.x >= 0 ? numbers.read(uint2(site)).x : 0U; };
    const uint own = numbers.read(position).x;
    const bool touching = numbered(nearest.xy) != 0U;
    Mosaic_piece{own != 0U ? own : numbered(nearest.zw), touching ? held.x + 1.0F : held.x, held.yz, touching ? 0.0F : mosaic.leading.line * whole_side(mosaic)}.write(pieces, edges, position);
}

// --- [COLORS]

[[kernel]] void imaging_mosaic_colors(metal::texture2d<float, metal::access::write> colors [[texture(0)]],
    metal::texture2d<float, metal::access::read> glasses [[texture(1)]],
    metal::texture2d<float, metal::access::read> borders [[texture(2)]],
    metal::texture2d<uint, metal::access::read> sites [[texture(3)]],
    metal::texture2d<float, metal::access::read> lines [[texture(4)]],
    const device Numbered_sum* sums [[buffer(0)]],
    constant imaging_mosaic& mosaic [[buffer(1)]]) {
    struct Match {
        float missed;
        float share;
        uint glass;
    };

    const uint2 position = grid_position();
    const uint piece = position.y * colors.get_width() + position.x;
    const float4 light = sums[piece].total();
    const float3 mean = unpremultiply(light).rgb;
    const Laid_site site =
        metal::is_null_texture(sites) ? Laid_site{float2(0.0F), float2(0.0F), float2(1.0F, 0.0F), piece} : Site_table(texture_extent(sites), whole_extent(mosaic)).read(sites, position);
    const auto on_hand = [&] {
        const Steps<grid_longest_side> hand(table_size(glasses));
        const float3 seen = rgb_to_oklab(mean);
        const auto matched = [&](const float mingling, const float3 held) {
            return fold(hand, Match{INFINITY, 0.0F, 0U}, [&](const uint index, const Match best) {
                const float3 glass = table_entry(glasses, index).rgb;
                const float3 way = glass - held;
                const float share = mingling * metal::saturate(safe_div(metal::dot(mean - held, way), metal::dot(way, way)));
                const float missed = metal::distance_squared(seen, rgb_to_oklab(mingling > 0.0F ? held + share * way : glass));
                return missed < best.missed ? Match{missed, share, index} : best;
            });
        };
        const float4 nearest = table_entry(glasses, matched(0.0F, float3(0.0F)).glass);
        const Match beside = matched(1.0F, nearest.rgb);
        return unit_draws(site.key, seeded(mosaic.setting.seed)).x < mosaic.setting.mingling * beside.share ? table_entry(glasses, beside.glass) : nearest;
    };
    const auto beside = [&] {
        const Contours contours = Contours::over(lines, whole_extent(mosaic));
        const Contours::Line line = contours.nearest(site.middle / contours.scale);
        const float row = site.laid() ? line.distance() * contours.scale.x / (2.0F * site.half_extent.y) : INFINITY;
        return uint2(uint(metal::min(row, float(grid_longest_side))), metal::min(uint(line.way.x < 0.0F), borders.get_height() - 1U));
    };
    const bool bordered = !metal::is_null_texture(borders) && !metal::is_null_texture(sites) && !metal::is_null_texture(lines);
    const uint2 row = bordered ? beside() : uint2(0U);
    const auto chosen = [&] { return bordered && row.x < borders.get_width() ? borders.read(row) : metal::is_null_texture(glasses) ? float4(mean, mosaic.setting.metal) : on_hand(); };
    colors.write(light.a > 0.0F ? chosen() : float4(0.0F), position);
}

// --- [SETTING]

[[host_name("imaging_mosaic")]] [[kernel]] void mosaic_shown(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> surface [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    metal::texture2d<uint, metal::access::read> pieces [[texture(3)]],
    metal::texture2d<float, metal::access::read> edges [[texture(4)]],
    metal::texture2d<float, metal::access::read> colors [[texture(5)]],
    metal::texture2d<uint, metal::access::read> sites [[texture(6)]],
    constant imaging_mosaic& mosaic [[buffer(0)]]) {
    struct Shown {
        float4 color;
        float4 surface;
    };

    const uint2 position = grid_position();
    const float4 source = picture.read(position);
    const Mosaic_piece piece = Mosaic_piece::read(pieces, edges, position);
    const auto set = [&] {
        const float2 extent = whole_extent(mosaic);
        const float side = whole_side(mosaic);
        const uint key = metal::is_null_texture(sites) ? piece.number : sites.read(Site_table(texture_extent(sites), extent).texel(piece.number)).w >> 16U;
        const Set_piece held =
            Set_piece::of(with<&Mosaic_piece::number>(piece, key), mosaic.setting, table_entry(colors, piece.number - 1U), side, (whole_point(mosaic, position) - 0.5F * extent) / side);
        return Shown{source.a > 0.0F ? associated(float4(held.light(), source.a)) : source, float4(held.height, metal::mix(held.face, held.bed, held.mortar), 1.0F - held.mortar)};
    };
    const Shown shown = piece.number != 0U ? set() : Shown{source, float4(0.0F)};
    write_bound(output, shown.color, position);
    write_bound(surface, shown.surface, position);
}
