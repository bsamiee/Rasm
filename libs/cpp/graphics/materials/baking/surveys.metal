#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/relief/domain.h"
#include "graphics/imaging/relief/heights.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/loss.h"
#include "graphics/materials/sampling/pages.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"

#include "region.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float piece_shares = 256.0F;
constexpr constant float piece_steps = 4096.0F;

constant bool before_stated [[function_constant(material_before_constant)]];

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Piece_sum {
    long area MEANING("Shares of a square texel") = 0L;
    long4 lanes MEANING("Those times each lane, in steps") = long4(0L);
};

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Entry of a piece in the table, taken where nobody has it yet, 0 where its turns are all held by others") auto claimed(
    device material_piece_sums* const pieces, const uint key, const uint entries) -> uint {
    struct Claim {
        uint probe;
        uint holder;

        auto next() const -> uint { return probe + uint(holder != 0U); }
    };

    const Claim last = fold(
        Steps<1U << 16U>(),
        Claim{0U, 0U},
        [&](const uint, const Claim held) {
            const uint probe = held.next();
            const auto word = reinterpret_cast<device metal::atomic_uint*>(&pieces[piece_entry(key, probe, entries)].key);
            uint found = 0U;
            const bool taken = metal::atomic_compare_exchange_weak_explicit(word, &found, key, metal::memory_order_relaxed, metal::memory_order_relaxed);
            return Claim{probe, taken ? key : found};
        },
        [&](const Claim held) { return held.holder != key && held.next() < material_piece_probes; });
    return last.holder == key ? piece_entry(key, last.probe, entries) : 0U;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_open_sky(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> relief [[texture(1)]],
    constant material_region& region [[buffer(2)]],
    constant material_supply_row* supplies [[buffer(material_supplies_buffer), function_constant(material_supplies_stated)]]) {
    const uint2 pixel = grid_position();
    const Supplies known{supplies, Raster_place{graphics::shading::sample_position(pixel)}, region};
    output.write(float4(known.opened(held_lanes(relief.read(pixel)))[3].value), pixel);
}

[[kernel]] void material_pieces_counted(metal::texture2d<uint, metal::access::read> elements [[texture(0)]],
    metal::texture2d<float, metal::access::read> relief [[texture(1)]],
    metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(3)]],
    metal::texture2d<uint, metal::access::read> slots [[texture(4)]],
    constant material_piece_measure& asked [[buffer(0)]],
    constant material_region& region [[buffer(2)]],
    device material_piece_sums* pieces [[buffer(3)]],
    constant material_supply_row* supplies [[buffer(material_supplies_buffer), function_constant(material_supplies_stated)]]) {
    const uint row = grid_position().x;
    const bool opens = asked.property == uint(material_property_sky);
    const auto weighed = [&](const uint2 pixel) -> Piece_sum {
        const float2 texel(region.domain.texel_size);
        const Surface_location site = metal::is_null_texture(positions) ? planar(float3(0.0F), texel) : surface_steps(positions, charts, pixel);
        const float shares = metal::length(metal::cross(site.dx, site.dy)) / (texel.x * texel.y) * piece_shares;
        const auto stored = [&] {
            const float4 found = relief.read(pixel);
            return opens ? float4(raster_up(found.xyz), found.w) : found;
        };
        const auto lanes = held_lanes(metal::is_null_texture(relief) ? flat_relief(asked.property) : stored());
        const float4 value = values_of(Supplies{supplies, Raster_place{graphics::shading::sample_position(pixel)}, region}.measured(asked.property, asked.radius, lanes));
        const bool counts = coverage_at(positions, slots, region, pixel) > 0.0F && present(value);
        const long area = long(metal::clamp(metal::rint(shares), 1.0F, 0x1p20F));
        return counts ? Piece_sum{area, area * long4(metal::rint(metal::clamp(value, -0x1p13F, 0x1p13F) * piece_steps))} : Piece_sum{};
    };
    each_run(
        elements.get_width(),
        [&](const uint column, const uint) { return elements.read(uint2(column, row)).x; },
        [&](const uint key, const uint start, const uint length) {
            const Piece_sum sum = fold(Steps<uint(imaging_relief_side)>(length), Piece_sum{}, [&](const uint step, const Piece_sum held) {
                const Piece_sum own = weighed(uint2(start + step, row));
                return Piece_sum{held.area + own.area, held.lanes + own.lanes};
            });
            const auto add = [&](device material_piece_sums& piece) {
                add_wide(piece.area, sum.area);
                each(Steps<material_piece_lanes>(), [&](const uint lane) { return add_wide(piece.sums[lane], sum.lanes[lane]); });
            };
            const uint entry = sum.area > 0L && key != 0U ? claimed(pieces, key, asked.side * asked.side) : 0U;
            add(pieces[0]);
            entry != 0U ? add(pieces[entry]) : void();
        });
}

[[kernel]] void material_pieces_averaged(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant material_piece_measure& asked [[buffer(0)]], const device material_piece_sums* pieces [[buffer(3)]]) {
    const uint2 at = grid_position();
    const device material_piece_sums& piece = pieces[at.y * asked.side + at.x];
    const float area = float(metal::max(wide_sum(piece.area), 1L)) * piece_steps;
    const float4 mean = float4(float(wide_sum(piece.sums[0])), float(wide_sum(piece.sums[1])), float(wide_sum(piece.sums[2])), float(wide_sum(piece.sums[3]))) / area;
    output.write(float4(float(piece.key & 0xFFFFU), float(piece.key >> 16U), 0.0F, 0.0F), at);
    output.write(asked.property == uint(material_property_sky) ? float4(safe_normalize(mean.xyz), mean.w) : mean, at + uint2(asked.side, 0U));
}

[[kernel]] void material_surrounded(metal::texture2d<float, metal::access::sample> sky [[texture(0)]],
    metal::texture2d<float, metal::access::read> ground [[texture(1)]],
    metal::texture2d<float, metal::access::sample> runoff [[texture(2)]],
    metal::texture2d<uint, metal::access::read> regions [[texture(3)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(4)]],
    metal::texture2d<float, metal::access::read> washed [[texture(5)]],
    metal::texture2d<float, metal::access::sample> soil [[texture(6)]],
    metal::texture2d<float, metal::access::sample> unworn [[texture(7)]],
    constant material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3), function_constant(before_stated)]],
    device Surface_state* states [[buffer(4)]],
    const device float* reached [[buffer(5), function_constant(material_reached_stated)]],
    const device material_point* points [[buffer(material_points_buffer), function_constant(material_points_stated)]],
    constant material_pages& table [[buffer(material_pages_buffer), function_constant(material_points_stated)]],
    const device material_listed* listed [[buffer(material_listed_buffer), function_constant(material_points_stated)]],
    const device uint* slots [[buffer(material_slots_buffer), function_constant(material_points_stated)]],
    constant material_supply_row* supplies [[buffer(material_supplies_buffer), function_constant(material_supplies_stated)]]) {
    const Bake_pixel texel{region};
    const auto surround = [&] {
        const bool separate = is_function_constant_defined(before_stated) && before_stated;
        const Surface_state held = separate ? before[texel.index] : states[texel.index];
        const Raster_place seat = raster_place(texel.pixel, held.site, region);
        const float2 windowed = seat.at + float2(window_origin(region));
        const auto nearest = [&](const float2 at, const imaging_relief_domain domain, const auto image) { return Raster_place{at}.texel(domain, texture_extent(image)); };
        const auto spread = [&](const auto image) __attribute__((always_inline)) { return spanning_duals(image, seat, region); };
        const auto pages = [&] { return Prepared_pages{table, listed, slots, points[texel.index].entry}; };
        const Supplies known{supplies, seat, region};
        const auto measured = [&] {
            const float2 pitch = material_has_points() ? float2(1.0F) : float2(region.domain.texel_size);
            return fold(Steps<material_shape_scales>(), held.surroundings.shapes, [&](const uint scale, metal::array<Surface_shape, material_shape_scales> shapes) {
                const float radius = metal::ldexp(region.finest, int(material_shape_octaves * scale));
                const Dual<2> relief = material_has_points() ? pages().relief(heights, within(held.site, region), radius) : relief_dual(heights, region.measured, windowed, radius);
                shapes[scale] = {safe_div(relief.slope, pitch), known.convexity(principal_curvature(relief, pitch).convexity, radius)};
                return shapes;
            });
        };
        const auto opened = [&]() __attribute__((always_inline)) {
            const auto& around = held.surroundings;
            const auto over = [&]() __attribute__((always_inline)) {
                const float4 found = sky.read(nearest(windowed, region.measured, sky));
                const float2 rate = 0.5F * central_difference([&](const float2 at) { return domain_sample(sky, region.measured, at, 0.0F).w; }, windowed, 1.0F);
                const auto lanes = held_lanes(float4(raster_up(found.xyz), 0.0F));
                return metal::array<Dual<2>, 4>{{lanes[0], lanes[1], lanes[2], seat.seen(Dual<2>(found.w, rate))}};
            };
            const auto joined = [&] { return known.opened(material_has_points() ? pages().seen(sky, within(held.site, region)) : over()); };
            return metal::is_null_texture(sky) ? metal::array<Dual<2>, 4>{{around.sky.x, around.sky.y, around.sky.z, around.visibility.field()}} : joined();
        }();
        const auto carried = [&] { return material_has_points() ? values_of(spread(washed)) : washed.read(nearest(windowed, region.measured, washed)); };
        const auto named = [&] { return regions.read(nearest(seat.at * float2(texture_extent(regions)) / float2(extent_of(region)), region.domain, regions)).x; };
        const auto flowing = [&] {
            const auto lanes = spread(runoff);
            return metal::array<Differential, 2>{{lanes[0], lanes[1]}};
        };
        const auto surrounded = [&](const Dual<2> loose, const Dual<2> water, const Dual<2> worn, const float laid) __attribute__((always_inline)) -> Surface_surroundings {
            return by_reference([&]() __attribute__((always_inline)) -> Surface_surroundings {
                return with<&Surface_surroundings::sky,
                    &Surface_surroundings::visibility,
                    &Surface_surroundings::shapes,
                    &Surface_surroundings::finest,
                    &Surface_surroundings::narrowest,
                    &Surface_surroundings::runoff,
                    &Surface_surroundings::loose,
                    &Surface_surroundings::water,
                    &Surface_surroundings::worn,
                    &Surface_surroundings::washed,
                    &Surface_surroundings::region>(held.surroundings,
                    values_of(opened).xyz,
                    opened[3],
                    region.finest > 0.0F ? measured() : held.surroundings.shapes,
                    region.finest > 0.0F ? region.finest : held.surroundings.finest,
                    region.finest > 0.0F ? region.finest : held.surroundings.narrowest,
                    metal::is_null_texture(runoff) ? held.surroundings.runoff : flowing(),
                    loose,
                    water,
                    worn,
                    !metal::is_null_texture(washed) ? carried()[region.lane & 3U]
                    : laid > 0.0F                   ? laid
                                                    : held.surroundings.washed,
                    metal::is_null_texture(regions) ? held.surroundings.region : named());
            });
        };
        const auto weathered = [&]() __attribute__((always_inline)) {
            const auto levels = spread(ground);
            const auto formed = [&] { return seat.seen(image_duals(heights, region.measured, windowed)[0]); };
            const Dual<2> worn = max((metal::is_null_texture(unworn) ? formed() : spread(unworn)[0]) - levels[0], 0.0F);
            const Surface_state left = held.with<&Surface_state::surroundings>(surrounded(max(levels[1], 0.0F), max(levels[2], 0.0F), separate ? worn : held.surroundings.worn, levels[3].value));
            return separate ? left : lowered(left, worn);
        };
        const auto wetted = [&](const Surface_state left) __attribute__((always_inline)) {
            const auto lanes = spread(soil);
            return left.with<&Surface_state::surroundings, &Surface_state::moisture>(with<&Surface_surroundings::matter>(left.surroundings, values_of(lanes).rgb), saturate(lanes[3]));
        };
        const bool has_erosion = !metal::is_null_texture(ground);
        const Surface_state left = has_erosion ? weathered() : held.with<&Surface_state::surroundings>(surrounded(held.surroundings.loose, held.surroundings.water, held.surroundings.worn, 0.0F));
        states[texel.index] = metal::is_null_texture(soil) ? left : wetted(left);
    };
    (is_function_constant_defined(material_reached_stated) && material_reached_stated && reached[texel.index] <= 0.0F) ? void() : surround();
}
