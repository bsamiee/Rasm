#include "graphics/imaging/relief/domain.h"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/materials/baking/region.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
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

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
    const bool2 repeats(table.across == metal_wrap_mode_code_periodic, table.down == metal_wrap_mode_code_periodic);
    const float2 inside = metal::select(metal::clamp(own.at, 0.5F * texel, float2(table.size) - 0.5F * texel), own.at, repeats);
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
