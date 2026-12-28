#include "graphics/imaging/relief/domain.h"
#include "graphics/materials/baking/delivery.h"
#include "graphics/materials/baking/region.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "pages.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint page_area = material_page_slot * material_page_slot;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POINTS]

auto seen_object(const metal::texture2d<float, metal::access::read> places,
    const metal::texture2d<uint, metal::access::read> slots,
    const device Material_object* const objects,
    const uint count,
    const uint2 pixel) -> uint {
    const float4 place = places.read(pixel);
    const auto named = [&] {
        const uint slot = slots.read(pixel).x;
        const uint found = partition_point(0U, count, [&](const uint entry) { return objects[entry].slot < slot; });
        return found < count && objects[found].slot == slot ? found : uint(material_object_absent);
    };
    return !present(place) || place.w <= 0.0F ? uint(material_object_absent) : metal::is_null_texture(slots) ? 0U : named();
}

auto seen_point(
    const metal::texture2d<float, metal::access::read> places, const metal::texture2d<float, metal::access::read> steps, constant Material_pages& table, const uint2 pixel, const float spacing)
    -> Surface_location {
    const float4 back = float4(table.turn) * float4(-1.0F, -1.0F, -1.0F, 1.0F);
    const float4 step = steps.read(pixel);
    const float4 moved = present(step) ? spacing * step : float4(0.0F);
    const metal::float2x2 sides(rotated(back, float3(moved.xy, 0.0F)).xy, rotated(back, float3(moved.zw, 0.0F)).xy);
    const metal::float2x2 footprint = footprint_along(sides, table.texel);
    return {rotated(back, places.read(pixel).xyz - float3(table.origin)), float3(footprint[0], 0.0F), float3(footprint[1], 0.0F)};
}

auto first_state(const Surface_location site,
    const Material_object own,
    const constant Material_region& region,
    constant Material_pages& table,
    const metal::texture2d<float, metal::access::sample> mesh,
    const metal::texture2d<float, metal::access::sample> relief) -> Surface_state {
    const Surface_location over = within(site, region);
    const float3 shape = metal::is_null_texture(mesh) ? float3(0.0F, 0.0F, 1.0F) : spanning_value(mesh, table, over.point.xy).xyz;
    const Surface_surroundings around{.sky = float3(0.0F, 0.0F, 1.0F), .visibility = Dual<2>(shape.z), .shapes = {{{float2(0.0F), shape.xy}}}};
    const Surface_state bare = unformed(spread(tiled(site, region), region), around, period_of(region)).with<&Surface_state::object>(Surface_object{own.object, own.instance, own.face});
    const auto risen = [&] { return bare.raised(spanning_duals(relief, table, over.point.xy)[0].pulled_back(metal::float2x2(over.dx.xy, over.dy.xy))); };
    return metal::is_null_texture(relief) ? bare : risen();
}

// --- [PAGES]

auto page_local(const uint entry) -> uint2 { return uint2(entry % page_area % material_page_slot, entry % page_area / material_page_slot); }

auto page_key(constant Material_pages& table, const uint object, const Surface_location over) -> uint {
    const Prepared_pages pages{table, nullptr, nullptr, object};
    const uint level = uint(pages.held_level(pages.level_of(metal::float2x2(over.dx.xy, over.dy.xy))));
    const Material_level held = table.level[level];
    const float2 page = metal::floor(pages.wrapped(over.point.xy) / (float2(held.texel) * float(material_page_side)));
    const uint2 within = uint2(metal::clamp(page, 0.0F, float2(held.pages.x, held.pages.y) - 1.0F));
    return object * table.count + held.before + within.y * held.pages.x + within.x + 1U;
}

auto note_key(device metal::atomic_uint* const keys, const uint key) -> void {
    const uint first = mixed_word(key);
    fold(
        Steps<material_page_probes>(),
        false,
        [&](const uint probe, const bool) {
            uint held = 0U;
            const bool taken = metal::atomic_compare_exchange_weak_explicit(&keys[(first + probe) % material_page_keys], &held, key, metal::memory_order_relaxed, metal::memory_order_relaxed);
            return taken || held == key;
        },
        [](const bool noted) { return !noted; });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [GATHERING]

[[kernel]] void material_points_counted(const metal::texture2d<float, metal::access::read> places [[texture(0)]],
    const metal::texture2d<float, metal::access::read> steps [[texture(1)]],
    const metal::texture2d<uint, metal::access::read> slots [[texture(2)]],
    constant Material_batch& batch [[buffer(0)]],
    const device Material_object* objects [[buffer(1)]],
    device metal::atomic_uint* counts [[buffer(2)]],
    device metal::atomic_uint* keys [[buffer(3)]],
    constant Material_pages& table [[buffer(material_pages_buffer)]]) {
    const uint2 pixel = grid_position();
    const uint object = seen_object(places, slots, objects, batch.objects, pixel);
    const bool seen = object != material_object_absent;
    const uint key = seen ? page_key(table, object, seen_point(places, steps, table, pixel, batch.spacing)) : 0U;
    const bool shared = metal::simd_min(key) == metal::simd_max(key);
    histogram_vote(counts, seen ? object : 0U, uint(seen));
    key != 0U && (!shared || metal::simd_is_first()) ? note_key(keys, key) : void();
}

[[kernel]] void material_points_gathered(const metal::texture2d<float, metal::access::read> places [[texture(0)]],
    const metal::texture2d<uint, metal::access::read> slots [[texture(2)]],
    constant Material_batch& batch [[buffer(0)]],
    const device Material_object* objects [[buffer(1)]],
    device metal::atomic_uint* starts [[buffer(2)]],
    device uint* targets [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const uint object = seen_object(places, slots, objects, batch.objects, pixel);
    const bool seen = object != material_object_absent;
    const uint common = metal::simd_max(seen ? object : 0U);
    const bool uniform = metal::simd_all(!seen || object == common);
    const uint entry = uniform ? reserved(starts[common], uint(seen)) : seen ? metal::atomic_fetch_add_explicit(&starts[object], 1U, metal::memory_order_relaxed) : 0U;
    seen ? void(targets[entry] = packed_texel(pixel)) : void();
}

// --- [STARTS]

[[kernel]] void material_points_listed(const metal::texture2d<float, metal::access::read> places [[texture(0)]],
    const metal::texture2d<uint, metal::access::read> slots [[texture(2)]],
    constant Material_batch& batch [[buffer(0)]],
    const device uint* targets [[buffer(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Material_object* objects [[buffer(3)]],
    device Material_point* points [[buffer(material_points_buffer)]]) {
    const uint index = Bake_pixel{region}.index;
    const uint target = targets[batch.first + index];
    const uint2 pixel = unpacked_texel(target);
    points[index] = {target, seen_object(places, slots, objects, batch.objects, pixel), metal::saturate(places.read(pixel).w), 0U};
}

[[kernel]] void material_points_placed(const metal::texture2d<float, metal::access::read> places [[texture(0)]],
    const metal::texture2d<float, metal::access::read> steps [[texture(1)]],
    const metal::texture2d<float, metal::access::sample> mesh [[texture(3)]],
    const metal::texture2d<float, metal::access::sample> relief [[texture(4)]],
    constant Material_batch& batch [[buffer(0)]],
    constant Material_region& region [[buffer(2)]],
    const device Material_object* objects [[buffer(3)]],
    device Surface_state* after [[buffer(4)]],
    const device Surface_location* moved [[buffer(7)]],
    const device Material_point* points [[buffer(material_points_buffer)]],
    constant Material_pages& table [[buffer(material_pages_buffer)]]) {
    const uint index = Bake_pixel{region}.index;
    const Material_point point = points[index];
    const auto seen = [&] { return placed(seen_point(places, steps, table, unpacked_texel(point.target), batch.spacing), region); };
    after[index] = first_state(moved != nullptr ? moved[index] : seen(), objects[point.object], region, table, mesh, relief);
}

[[kernel]] void material_pages_listed(constant Material_batch& batch [[buffer(0)]],
    const device Material_page* pages [[buffer(1)]],
    constant Material_region& region [[buffer(2)]],
    device Material_point* points [[buffer(material_points_buffer)]]) {
    const uint index = Bake_pixel{region}.index;
    const uint entry = batch.first + index;
    const Material_page page = pages[entry / page_area];
    points[index] = {packed_texel(unpacked_texel(page.corner) + page_local(entry)), page.object, 1.0F, 0U};
}

[[kernel]] void material_pages_placed(const metal::texture2d<float, metal::access::sample> mesh [[texture(3)]],
    const metal::texture2d<float, metal::access::sample> relief [[texture(4)]],
    constant Material_batch& batch [[buffer(0)]],
    const device Material_page* pages [[buffer(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Material_object* objects [[buffer(3)]],
    device Surface_state* after [[buffer(4)]],
    const device Surface_location* moved [[buffer(7)]],
    constant Material_pages& table [[buffer(material_pages_buffer)]]) {
    const uint index = Bake_pixel{region}.index;
    const uint entry = batch.first + index;
    const Material_page page = pages[entry / page_area];
    const float2 texel(page.texel);
    const float2 at = (float2(int2(page.x, page.y) + int2(page_local(entry))) + 0.5F) * texel;
    const bool2 repeats(table.across == metal_wrap_mode_code_periodic, table.down == metal_wrap_mode_code_periodic);
    const float2 inside = metal::select(metal::clamp(at, 0.5F * texel, float2(table.size) - 0.5F * texel), at, repeats);
    const Surface_location flat{float3(inside, 0.0F), float3(texel.x, 0.0F, 0.0F), float3(0.0F, texel.y, 0.0F)};
    after[index] = first_state(moved != nullptr ? moved[index] : placed(flat, region), objects[page.object], region, table, mesh, relief);
}

// --- [DELIVERY]

[[kernel]] void material_points_rows(const metal::texture2d_array<float, metal::access::write> rows [[texture(0)]],
    const metal::texture2d_array<float, metal::access::write> output [[texture(1)]],
    constant ulong& wanted [[buffer(0)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]],
    const device Material_point* points [[buffer(material_points_buffer)]]) {
    const Bake_pixel texel{region};
    const Material_point point = points[texel.index];
    const uint2 target = unpacked_texel(point.target);
    each_row(texel_of(state[texel.index], point.coverage), [&](const uint row, const float4 value) {
        (region.rows >> row & 1UL) != 0UL ? rows.write(value, texel.stored, material_row_slice(region.rows, row)) : void();
        (wanted >> row & 1UL) != 0UL ? output.write(value, target, material_row_slice(wanted, row)) : void();
        return 0;
    });
}

template <typename Channel>
[[kernel]] void material_points_exported(const metal::texture2d<Channel, metal::access::write> output [[texture(0)]],
    const metal::texture2d_array<float, metal::access::read> rows [[texture(1)]],
    constant Delivery_lanes& lanes [[buffer(0)]],
    constant Material_region& region [[buffer(2)]],
    const device Material_point* points [[buffer(material_points_buffer)]]) {
    const Bake_pixel texel{region};
    output.write(delivered<Channel>(lanes, [&](const uint row) { return rows.read(texel.stored, material_row_slice(region.rows, row)); }), unpacked_texel(points[texel.index].target));
}

INSTANTIATE("material_points_exported", kernel, material_points_exported, float);
INSTANTIATE("material_points_exported_integer", kernel, material_points_exported, int);
INSTANTIATE("material_points_exported_counts", kernel, material_points_exported, uint);

// --- [MEASURES]

[[kernel]] void material_points_measured(device Texel_range& range [[buffer(0)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]],
    const device Material_point* points [[buffer(material_points_buffer)]]) {
    const uint index = Bake_pixel{region}.index;
    note_range(range, texel_of(state[index], points[index].coverage), true);
}

[[kernel]] void material_points_joined(constant Material_batch& batch [[buffer(0)]],
    device material_texel* joined [[buffer(1)]],
    const device Surface_state* state [[buffer(3)]],
    const device Material_point* points [[buffer(material_points_buffer)]]) {
    const uint group = grid_index().x;
    const uint first = group * material_points_together;
    const auto area = fold(Steps<material_points_together>(metal::subsat(batch.count, first)), Material_area{}, [&](const uint offset, const Material_area& held) __attribute__((always_inline)) {
        return held.joined(texel_of(state[first + offset], points[first + offset].coverage));
    });
    joined[batch.first + group] = area.mean;
}

[[kernel]] void material_texels_joined(constant Material_batch& batch [[buffer(0)]], device material_texel* joined [[buffer(1)]], const device material_texel* texels [[buffer(3)]]) {
    const uint group = grid_index().x;
    const uint first = group * material_points_together;
    const auto area = fold(Steps<material_points_together>(metal::subsat(batch.count, first)), Material_area{}, [&](const uint offset, const Material_area& held) __attribute__((always_inline)) {
        const material_texel next = texels[batch.first + first + offset];
        return held.joined(next);
    });
    joined[group] = area.mean;
}
