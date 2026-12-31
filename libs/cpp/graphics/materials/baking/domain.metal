#include "graphics/imaging/relief/domain.h"
#include "graphics/imaging/relief/regions.h"
#include "graphics/materials/composition.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/layouts/drawn.h"
#include "graphics/materials/layouts/unit_list.h"
#include "graphics/materials/loss.h"
#include "graphics/materials/sampling/pages.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"

#include "region.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool stock_stated [[function_constant(material_stock_constant)]];
constant bool outlines_stated [[function_constant(material_outlines_constant)]];
constant bool places_stated [[function_constant(material_places_constant)]];
constant bool regions_stated [[function_constant(material_regions_constant)]];

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("What is given of a surface, over what it holds. Once it is formed, what is given of the finished one is stated again") [[gnu::always_inline]] inline auto stated_on(
    const Surface_state bare, const Supplies known, const bool formed) -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        return fold(Steps<material_supplies_most>(material_supply_count()), bare, [&](const uint index, const Surface_state held) __attribute__((always_inline)) {
            const uint property = known.rows[index].property;
            const auto given = [&]() __attribute__((always_inline)) {
                const bool named = material_property_is_identity(property);
                const uint name = named ? known.name(index) : 0U;
                const Supplied own = named ? Supplied{{}, float(name != 0U)} : known.lanes(index);
                const Field_sample value{own.lanes[0], own.lanes[1], own.lanes[2], own.lanes[3]};
                return formed && property == uint(material_property_height) ? lowered(held, (held.coat.without_unresolved_variance() - own.lanes[0]) * own.share)
                                                                            : adjusted(held, material_property(property), field_operation_over, value, name, own.share);
            };
            return material_property_is_measured(property) || (formed && known.rows[index].finished == 0U) ? held : given();
        });
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_placed(metal::texture2d<float, metal::access::read> positions [[texture(0)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(1)]],
    metal::texture2d<float, metal::access::read> distances [[texture(2)]],
    metal::texture2d<uint, metal::access::read> units [[texture(3)]],
    constant material_region& region [[buffer(2)]],
    constant imaging_region_stock* stock [[buffer(3), function_constant(stock_stated)]],
    device Surface_state* after [[buffer(4)]],
    const device material_set_unit* rows [[buffer(5), function_constant(stock_stated)]],
    const device field_tree* outlines [[buffer(6), function_constant(outlines_stated)]],
    const device Surface_location* places [[buffer(7), function_constant(places_stated)]],
    const device imaging_region* regions [[buffer(8), function_constant(regions_stated)]],
    const device material_point* points [[buffer(material_points_buffer), function_constant(material_points_stated)]],
    constant material_supply_row* supplies [[buffer(material_supplies_buffer), function_constant(material_supplies_stated)]]) {
    const Bake_pixel texel{region};
    const float2 step(region.domain.texel_size);
    const auto stated = [&] { return surface_steps(positions, charts, texel.pixel); };
    const auto flat = [&] { return planar(float3(graphics::shading::sample_position(continued_pixel(region, texel.pixel)) * step, 0.0F), step); };
    const auto listed = [&] { return place_of(points[texel.index]).shifted(float3(float2(uint2(region.continued.x, region.continued.y)) * size_of(region), 0.0F)); };
    const auto shown = [&] { return placed(material_has_points() ? listed() : metal::is_null_texture(positions) ? flat() : stated(), region); };
    const bool moved = is_function_constant_defined(places_stated) && places_stated;
    const Surface_location place = spread(tiled(moved ? places[texel.index] : shown(), region), region);
    const Raster_place seat = raster_place(texel.pixel % extent_of(region), place, region);
    const uint2 raster = seat.texel(region.domain, extent_of(region));
    const Supplies known{supplies, seat, region};
    const auto sky = known.opened(held_lanes(float4(0.0F, 0.0F, 1.0F, 1.0F)));
    const Surface_surroundings around{
        .sky = values_of(sky).xyz,
        .visibility = sky[3],
        .shapes = collected<material_shape_scales>(
            [&](const uint scale) { return Surface_shape{float2(0.0F), known.convexity(float2(0.0F), metal::ldexp(region.finest, int(material_shape_octaves * scale)))}; }),
        .narrowest = region.finest,
        .rightward = !metal::is_null_texture(positions) && chart_mirrored(read_or(charts, texel.pixel, uint4(0U)).x) ? -1.0F : 1.0F
    };
    const Pattern_period period = period_of(region);
    const auto owner = [&] {
        const material_point own = points[texel.index];
        return Surface_object{own.object, own.instance, own.face};
    };
    const Surface_state bare = unformed(place, around, period).with<&Surface_state::object>(material_has_points() ? owner() : Surface_object{region.object, region.instance, region.face});
    const Surface_state risen = stated_on(bare, known, false);
    const auto drawn = [&] {
        const bool pictured = !is_function_constant_defined(outlines_stated) || !outlines_stated;
        const bool mapped = is_function_constant_defined(regions_stated) && regions_stated;
        const uint4 entry = pictured ? units.read(raster) : uint4(0U);
        const bool meshed = entry.x != 0U && mapped;
        const imaging_region found = meshed ? regions[entry.x] : imaging_region{};
        const auto steps = [&] {
            const Surface_location there = stated();
            return float2(metal::length(there.dx), metal::length(there.dy));
        };
        const auto pictured_place = [&] { return Surface_location{float3(seat.at * step, 0.0F), float3(seat.steps[0] * step, 0.0F), float3(seat.steps[1] * step, 0.0F)}; };
        const Surface_location own = meshed ? found.laid(within(place, region)) : pictured ? pictured_place() : place;
        const auto texels = [&]() -> Drawn_edge {
            const float4 edge = distances.read(raster);
            const float2 slope = edge.yz * (mapped ? steps() : step);
            const float distance = metal::abs(edge.x) < float(HALF_MAX) ? edge.x : metal::copysign(FLT_MAX, edge.x);
            return {
                seat.seen(Dual<2>(distance + metal::dot(slope, seat.beside()), slope)),
                entry.x != 0U ? entry.x : uint(field_none),
                raster_up(float3(float2(as_type<int2>(entry.yz)) * size_of(region), 0.0F)).xy
            };
        };
        const auto drawing = [&] {
            const auto side = [&](const float3 way) { return raster_up(rotated(region.turn, way)).xy; };
            const metal::float2x2 repeat(side(float3(period.length.x, 0.0F, 0.0F)), side(float3(0.0F, period.length.y, 0.0F)));
            return Drawn_outlines{outlines, raster_up(float3(region.origin)).xy, repeat};
        };
        const Drawn_edge edge = pictured ? texels() : drawing().at(own);
        const bool unfired = !pictured && edge.unit != field_none && rows[edge.unit].unfired != 0U;
        const auto laid = [&]() __attribute__((always_inline)) {
            const material_set_unit row = rows[edge.unit];
            const Drawn_unit unit = Drawn_unit::of(row, *stock, own, edge.copy);
            const auto on_mesh = [&]() __attribute__((always_inline)) {
                const Surface_location middle = placed(Surface_location{float3(found.centroid), float3(found.axis), float3(found.across)}, region);
                return with<&Surface_unit::center, &Surface_unit::along>(unit.laid, metal::packed_float3(middle.point), metal::packed_float3(middle.dx));
            };
            const auto across = [&]() __attribute__((always_inline)) {
                const Drawn_edge next = drawing().at(own, edge.unit, edge.copy);
                const auto joined = [&]() __attribute__((always_inline)) {
                    const Drawn_unit other = Drawn_unit::of(rows[next.unit], *stock, own, next.copy);
                    const float3 center = float3(other.laid.center) + float3(edge.copy - next.copy, 0.0F);
                    return with<&Surface_unit::neighbor, &Surface_unit::neighbor_center, &Surface_unit::neighbor_half_extent, &Surface_unit::neighbor_along, &Surface_unit::set_out>(
                        unit.laid, other.laid.own, metal::packed_float3(center), other.laid.half_extent, other.laid.along, Differential(0.5F * (edge.distance - next.distance)));
                };
                return next.unit != field_none ? joined() : with<&Surface_unit::set_out>(unit.laid, Differential(edge.distance));
            };
            return risen
                .with<&Surface_state::stock, &Surface_state::element, &Surface_state::lot, &Surface_state::unit>(pictured ? placed(unit.stock, region) : unit.stock,
                    uint(row.element),
                    uint(row.lot),
                    meshed    ? on_mesh()
                    : unfired ? across()
                              : unit.laid)
                .raised(unit.lift);
        };
        const bool inside = edge.unit != field_none && (pictured || unfired || edge.distance.value <= outlines->seam);
        return (inside ? laid() : risen).with<&Surface_state::edge>(edge.distance);
    };
    after[texel.index] = is_function_constant_defined(stock_stated) && stock_stated ? drawn() : risen;
}

[[kernel]] void material_finished(constant material_region& region [[buffer(2)]],
    device Surface_state* state [[buffer(4)]],
    constant material_history& history [[buffer(material_history_slot), function_constant(material_has_losses)]],
    constant material_supply_row* supplies [[buffer(material_supplies_buffer), function_constant(material_supplies_stated)]]) {
    const Bake_pixel texel{region};
    const Surface_state held = state[texel.index];
    const Surface_state given = stated_on(held, Supplies{supplies, raster_place(texel.pixel, held.site, region), region}, true);
    const bool kept = material_has_losses ? history.kept != nullptr : false;
    state[texel.index] = given;
    kept ? void(history.kept[texel.index] = Differential(given.coat)) : void();
}

[[kernel]] void material_region_units(const device imaging_region* found [[buffer(0)]], constant uint& rolled [[buffer(1)]], device material_set_unit* units [[buffer(3)]]) {
    const uint entry = grid_index().x;
    const imaging_region own = found[entry];
    material_set_unit unit{};
    unit.middle = packed_float2(raster_up(rolled != 0U ? float3(0.0F) : float3(own.centroid)).xy);
    unit.along = packed_float2(raster_up(rolled != 0U ? float3(1.0F, 0.0F, 0.0F) : float3(own.axis)).xy);
    unit.size = packed_float2(2.0F * float2(own.half_extent));
    unit.element = own.key + 1U;
    units[entry] = unit;
}
