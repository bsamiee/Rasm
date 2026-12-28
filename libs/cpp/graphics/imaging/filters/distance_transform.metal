#include <metal_stdlib>

#include "distance_transform.h"
#include "graphics/shading/kernel.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto offset_storage(device packed_ushort2* const storage, const uint2 extent, const imaging_distance_transform transform) -> device short* {
    return reinterpret_cast<device short*>(storage + imaging_distance_sets(transform) * imaging_distance_laps(transform.down) * extent.x * extent.y);
}

static inline auto site_label(const int4 sites) -> float4 { return float4(sites + 1) / float(USHRT_MAX); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_distance_rows(
    metal::texture2d<float, metal::access::read> mask [[texture(0)]], device packed_ushort2* storage [[buffer(0)]], constant imaging_distance_transform& settings [[buffer(1)]]) {
    const imaging_distance_transform transform = settings;
    const uint2 line = grid_position();
    const uint2 extent = texture_extent(mask);
    const uint sets = imaging_distance_sets(transform);
    const bool4 channels = bool4((uint4(line.y == 0U ? transform.first : transform.second) >> uint4(0U, 1U, 2U, 3U)) & 1U);
    const bool sought = line.y == 0U || transform.complement == 0U;
    device short* const offsets = offset_storage(storage, extent, transform) + sets * line.x * extent.x + line.y;
    site_offsets(
        extent.x, imaging_distance_laps(transform.across), offsets, sets, [&](const uint column) { return metal::any(mask.read(uint2(column, line.x)) > transform.threshold && channels) == sought; });
}

[[kernel]] void imaging_distance_columns(
    metal::texture2d<float, metal::access::read> mask [[texture(0)]], device packed_ushort2* storage [[buffer(0)]], constant imaging_distance_transform& settings [[buffer(1)]]) {
    const imaging_distance_transform transform = settings;
    const uint2 line = grid_position();
    const uint2 extent = texture_extent(mask);
    const uint sets = imaging_distance_sets(transform);
    const uint place = sets * line.x + line.y;
    const float aspect = metal::precise::divide(transform.texel_size.x, transform.texel_size.y);
    const Site_column column{offset_storage(storage, extent, transform) + place, storage + place, uint2(sets * extent.x), extent.y, imaging_distance_laps(transform.down), aspect * aspect};
    column.walk([&](const uint row, const uint held, const uint) {
        const auto nearest = [&] {
            const uint from = ushort2(column.site(held - 1U)).x;
            const int across = int(line.x) - column.offset(from);
            const int width = int(extent.x);
            return ushort2(uint2(uint(across < 0 ? across + width : across < width ? across : across - width), column.folded(from)));
        };
        column.site(row) = held > 0U ? nearest() : ushort2(USHRT_MAX);
    });
}

[[kernel]] void imaging_distance_sites(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device packed_ushort2* storage [[buffer(0)]], constant imaging_distance_transform& settings [[buffer(1)]]) {
    const uint2 position = grid_position();
    const Nearest_sites nearest{storage, texture_extent(output), settings};
    output.write(site_label(int4(nearest(position, 0U), nearest(position, 1U))), position);
}

[[kernel]] void imaging_distance_field(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device packed_ushort2* storage [[buffer(0)]], constant imaging_distance_transform& settings [[buffer(1)]]) {
    const imaging_distance_transform transform = settings;
    const uint2 position = grid_position();
    const int2 extent = int2(texture_extent(output));
    const Nearest_sites nearest{storage, uint2(extent), transform};
    const int2 first = nearest(position, 0U);
    const bool inside = metal::all(first == int2(position));
    const int2 site = inside ? nearest(position, 1U) : first;
    const float side = inside ? -1.0F : 1.0F;
    const auto measured = [&] {
        const int2 straight = int2(position) - site;
        const bool2 repeats(transform.across == metal_wrap_mode_code_periodic, transform.down == metal_wrap_mode_code_periodic);
        const float2 reach = float2(metal::select(straight, straight - metal::select(-extent, extent, straight > 0), repeats && 2 * metal::abs(straight) > extent));
        const float2 offset = reach * float2(transform.texel_size);
        const float distance = metal::length(offset);
        return float4(side * (distance - 0.5F * safe_div(distance, metal::length(reach))), side * safe_normalize(offset), 1.0F);
    };
    output.write(site.x >= 0 ? measured() : float4(side * HALF_MAX, 0.0F, 0.0F, 1.0F), position);
}
