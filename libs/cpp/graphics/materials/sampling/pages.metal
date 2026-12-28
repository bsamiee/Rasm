#include "graphics/imaging/relief/domain.h"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/sky_view.h"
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

// --- [TYPES] ---------------------------------------------------------------------------

struct Page_texel {
    Material_page page;
    uint2 local;
    uint2 stored;
    float2 at;

    static auto under(const device Material_page* const pages, const uint2 pixel) -> Page_texel {
        const Material_page page = pages[pixel.y / material_page_slot];
        const uint2 local(pixel.x, pixel.y % material_page_slot);
        return {page, local, unpacked_texel(page.corner) + local, (float2(int2(page.x, page.y) + int2(local)) + 0.5F) * float2(page.texel)};
    }
};

struct Seen_point {
    float3 at;
    uint entry;
    uint run;

    auto seen() const -> bool { return entry != material_object_absent; }

    static auto of(const metal::texture2d<float, metal::access::read> places,
        const metal::texture2d<uint, metal::access::read> slots,
        const constant Material_batch& batch,
        const device Material_object* const objects,
        constant Material_pages& table,
        const uint2 pixel) -> Seen_point {
        const float4 place = places.read(pixel);
        const auto named = [&] {
            const uint slot = slots.read(pixel).x;
            const uint found = partition_point(0U, batch.objects, [&](const uint entry) { return objects[entry].slot < slot; });
            return found < batch.objects && objects[found].slot == slot ? found : uint(material_object_absent);
        };
        const auto shown = [&]() -> Seen_point {
            const float3 at = rotated(back_of(table), place.xyz - float3(table.origin));
            const float2 within = repeated(table, at.xy);
            const uint entry = metal::is_null_texture(slots) ? 0U : named();
            const uint2 closes(within < float2(table.closing));
            return {float3(within, at.z), entry, entry != material_object_absent ? entry + (closes.x | (closes.y << 1U)) * batch.objects : 0U};
        };
        return present(place) && place.w > 0.0F ? shown() : Seen_point{float3(0.0F), uint(material_object_absent), 0U};
    }

    auto spread(const metal::texture2d<float, metal::access::read> steps, constant Material_pages& table, const uint2 pixel, const float spacing) const -> Surface_location {
        const float4 step = steps.read(pixel);
        const float4 moved = present(step) ? spacing * step : float4(0.0F);
        const metal::float2x2 sides(rotated(back_of(table), float3(moved.xy, 0.0F)).xy, rotated(back_of(table), float3(moved.zw, 0.0F)).xy);
        const metal::float2x2 footprint = footprint_along(sides, table.texel);
        return {at, float3(footprint[0], 0.0F), float3(footprint[1], 0.0F)};
    }

private:
    static auto back_of(constant Material_pages& table) -> float4 { return float4(table.turn) * float4(-1.0F, -1.0F, -1.0F, 1.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

// --- [POINTS]

[[kernel]] void material_points_counted(const metal::texture2d<float, metal::access::read> places [[texture(0)]],
    const metal::texture2d<float, metal::access::read> steps [[texture(1)]],
    const metal::texture2d<uint, metal::access::read> slots [[texture(2)]],
    constant Material_batch& batch [[buffer(0)]],
    const device Material_object* objects [[buffer(1)]],
    device metal::atomic_uint* counts [[buffer(2)]],
    device metal::atomic_uint* keys [[buffer(3)]],
    constant Material_pages& table [[buffer(material_pages_buffer)]]) {
    const uint2 pixel = grid_position();
    const Seen_point point = Seen_point::of(places, slots, batch, objects, table, pixel);
    const uint key = point.seen() ? page_key(table, point.entry, point.spread(steps, table, pixel, batch.spacing)) : 0U;
    const bool shared = metal::simd_min(key) == metal::simd_max(key);
    histogram_vote(counts, point.run, uint(point.seen()));
    key != 0U && (!shared || metal::simd_is_first()) ? note_key(keys, key) : void();
}

[[kernel]] void material_points_gathered(const metal::texture2d<float, metal::access::read> places [[texture(0)]],
    const metal::texture2d<uint, metal::access::read> slots [[texture(2)]],
    constant Material_batch& batch [[buffer(0)]],
    const device Material_object* objects [[buffer(1)]],
    device metal::atomic_uint* starts [[buffer(2)]],
    device uint* targets [[buffer(3)]],
    constant Material_pages& table [[buffer(material_pages_buffer)]]) {
    const uint2 pixel = grid_position();
    const Seen_point point = Seen_point::of(places, slots, batch, objects, table, pixel);
    const bool seen = point.seen();
    const uint common = metal::simd_max(point.run);
    const bool uniform = metal::simd_all(!seen || point.run == common);
    const uint entry = uniform ? reserved(starts[common], uint(seen)) : seen ? metal::atomic_fetch_add_explicit(&starts[point.run], 1U, metal::memory_order_relaxed) : 0U;
    seen ? void(targets[entry] = packed_texel(pixel)) : void();
}

[[kernel]] void material_points_listed(const metal::texture2d<float, metal::access::read> places [[texture(0)]],
    const metal::texture2d<float, metal::access::read> steps [[texture(1)]],
    const metal::texture2d<uint, metal::access::read> slots [[texture(2)]],
    constant Material_batch& batch [[buffer(0)]],
    const device uint* targets [[buffer(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Material_object* objects [[buffer(3)]],
    device Material_point* points [[buffer(material_points_buffer)]],
    constant Material_pages& table [[buffer(material_pages_buffer)]]) {
    const uint index = Bake_pixel{region}.index;
    const uint target = targets[batch.first + index];
    const uint2 pixel = unpacked_texel(target);
    const Seen_point point = Seen_point::of(places, slots, batch, objects, table, pixel);
    points[index] = listed_point(point.spread(steps, table, pixel, batch.spacing), target, point.entry, objects[point.entry], metal::saturate(places.read(pixel).w));
}

// --- [MEAN]

[[kernel]] void material_joined(constant Material_batch& batch [[buffer(0)]],
    device material_texel* joined [[buffer(1)]],
    const device Surface_state* state [[buffer(3)]],
    const device material_texel* texels [[buffer(4)]],
    const device Material_point* points [[buffer(material_points_buffer), function_constant(material_has_points)]]) {
    const uint group = grid_index().x;
    const uint first = group * material_points_together;
    const auto texel_at = [&](const uint at) __attribute__((always_inline)) -> material_texel { return material_has_points ? texel_of(state[at], points[at].coverage) : texels[at]; };
    const auto area = fold(Steps<material_points_together>(metal::subsat(batch.count, first)), Material_area{}, [&](const uint offset, const Material_area& held) __attribute__((always_inline)) {
        const material_texel next = texel_at(first + offset);
        return held.joined(next);
    });
    joined[batch.first + group] = area.mean;
}

// --- [HEIGHTS]

[[kernel]] void material_pages_listed(constant Material_batch& batch [[buffer(0)]],
    const device Material_page* pages [[buffer(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Material_object* objects [[buffer(3)]],
    device Material_point* points [[buffer(material_points_buffer)]],
    constant Material_pages& table [[buffer(material_pages_buffer)]]) {
    const uint index = Bake_pixel{region}.index;
    const uint entry = batch.first + index;
    const Page_texel own = Page_texel::under(pages, uint2(entry % material_page_slot, entry / material_page_slot));
    const float2 texel(own.page.texel);
    const float2 inside = metal::clamp(repeated(table, own.at), 0.5F * texel, float2(table.size) - 0.5F * texel);
    points[index] = listed_point(planar(float3(inside, 0.0F), texel), packed_texel(own.stored), own.page.object, objects[own.page.object], 1.0F);
}

[[kernel]] void material_pages_raised(const metal::texture2d<float, metal::access::write> heights [[texture(0)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]],
    const device Material_point* points [[buffer(material_points_buffer)]]) {
    const uint index = Bake_pixel{region}.index;
    const Dual<2> coat = state[index].coat;
    heights.write(float4(coat.value), unpacked_texel(points[index].target));
}

// --- [MEASURES]

[[kernel]] void material_pages_opened(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    const metal::texture2d<float, metal::access::sample> mesh [[texture(2)]],
    constant Relief_sky_view& settings [[buffer(0)]],
    const device Material_page* pages [[buffer(1)]],
    constant Material_pages& table [[buffer(material_pages_buffer)]],
    const device Material_listed* listed [[buffer(material_listed_buffer)]],
    const device uint* slots [[buffer(material_slots_buffer)]]) {
    const Page_texel own = Page_texel::under(pages, grid_position());
    const Prepared_pages prepared{table, listed, slots, own.page.object};
    const float2 texel(own.page.texel);
    const auto height = [&](const int2 step) {
        const int2 near = int2(own.local) + step;
        return metal::any(near < 0 || near >= int2(material_page_slot)) ? NAN : heights.read(uint2(int2(own.stored) + step)).r;
    };
    const auto sampled = [&](const float2 offset, const float level) { return prepared.height(heights, own.at + offset * texel, float(own.page.level) + level); };
    const float4 sky = sky_view(
        safe_div(height_slope(height), texel), settings.slices, [&](const float2 along, const float tangent) { return horizon_slope(sampled, texel, settings, height(int2(0)), along, tangent); });
    const float open = metal::is_null_texture(mesh) ? 1.0F : spanning_value(mesh, table, own.at).z;
    output.write(float4(raster_up(sky.xyz), sky.w * open), own.stored);
}

[[kernel]] void material_pages_curved(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> heights [[texture(1)]],
    const metal::texture2d<float, metal::access::sample> mesh [[texture(2)]],
    constant Relief_curvature& settings [[buffer(0)]],
    const device Material_page* pages [[buffer(1)]],
    constant Material_pages& table [[buffer(material_pages_buffer)]],
    const device Material_listed* listed [[buffer(material_listed_buffer)]],
    const device uint* slots [[buffer(material_slots_buffer)]]) {
    const Page_texel own = Page_texel::under(pages, grid_position());
    const Prepared_pages prepared{table, listed, slots, own.page.object};
    const Dual<2> relief = prepared.duals(heights, own.at, metal::max(prepared.level_of(settings.radius), float(own.page.level)))[0];
    const auto [convexity, axis] = principal_curvature(relief, float2(1.0F));
    const float2 body = metal::is_null_texture(mesh) ? float2(0.0F) : spanning_value(mesh, table, own.at).xy;
    output.write(float4(combine_curvatures(convexity, body), axis), own.stored);
}

// --- [GIVEN_MAPS]

[[kernel]] void material_map_spanned(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::sample> map [[texture(1)]],
    constant Material_pages& table [[buffer(material_pages_buffer)]]) {
    const uint2 pixel = grid_position();
    output.write(spanning_value(map, table, shading::sample_position(pixel) / float2(texture_extent(output)) * float2(table.size)), pixel);
}

[[kernel]] void material_map_spanned_counts(const metal::texture2d<uint, metal::access::write> output [[texture(0)]], const metal::texture2d<uint, metal::access::read> map [[texture(1)]]) {
    const uint2 pixel = grid_position();
    const float2 share = shading::sample_position(pixel) / float2(texture_extent(output));
    output.write(map.read(metal::min(uint2(share * float2(texture_extent(map))), texture_extent(map) - 1U)), pixel);
}
