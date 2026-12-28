#include <metal_stdlib>

#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "halftones.h"
#include "plates.h"
#include "processes.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto marks_edge(const Plate_marks marks, const float2 half_trim, const float2 point) -> float {
    const float2 beyond = metal::abs(point) - half_trim;
    const auto line = [&](const float across, const float from, const float to, const float along) {
        return metal::max(metal::abs(across) - 0.5F * marks.width, metal::max(from - along, along - to));
    };
    const auto cropped = [&] {
        const float reach = marks.distance + marks.length;
        return metal::min(line(beyond.y, marks.distance, reach, beyond.x), line(beyond.x, marks.distance, reach, beyond.y));
    };
    const auto targeted = [&] {
        const float away = marks.distance + 1.5F * marks.target;
        const auto target = [&](const float2 offset) {
            const float ring = metal::abs(metal::length(offset) - 0.6F * marks.target) - 0.5F * marks.width;
            const float2 arms = metal::abs(offset);
            return metal::min(ring, metal::min(line(arms.y, 0.0F, marks.target, arms.x), line(arms.x, 0.0F, marks.target, arms.y)));
        };
        return metal::min(target(float2(beyond.x - away, point.y)), target(float2(point.x, beyond.y - away)));
    };
    return metal::min(marks.length > 0.0F ? cropped() : INFINITY, marks.target > 0.0F ? targeted() : INFINITY);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_plate_bits(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> separations [[texture(1)]],
    metal::texture2d<float, metal::access::read> thresholds [[texture(2)]],
    metal::texture2d_array<float, metal::access::sample> dots [[texture(3)]],
    metal::texture2d<float, metal::access::sample> bends [[texture(4)]],
    metal::texture2d_array<float, metal::access::sample> labels [[texture(5)]],
    metal::array<metal::texture2d<float, metal::access::read>, screen_tile_fields> stripes [[texture(6)]],
    metal::array<metal::texture2d<float, metal::access::read>, screen_tile_fields> waves [[texture(14)]],
    const device Print_process& process [[buffer(0)]],
    constant Plate_setter& setter [[buffer(2)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::nearest);
    constexpr uint patches = 11U;
    const uint3 position = grid_index();
    const uint index = position.z;
    const device Print_plate& plate = print_plates(process)[metal::min(index, uint(plate_limit_count) - 1U)];
    const Plate_marks marks = setter.marks;
    const float2 size(process.size);
    const float2 half_trim = 0.5F * float2(setter.trim);
    const float pitch = meters_per_inch / setter.resolution;
    const uint columns = plate_extent(setter).columns;
    const uint chance = branch(seeded(process.screen), index);
    const bool mirrored = (uint(setter.flags) & uint(setter_flags_mirrored)) != 0U;
    const bool reversed = (uint(setter.flags) & uint(setter_flags_reversed)) != 0U;

    const auto screened = [&](const float2 point, const auto tone) {
        const float2 within = point - float2(process.place);
        const Screen_bend bend = screen_bend(bends, size, within);
        return exposed_edge(
                   plate, thresholds, index, tone, point, pitch, chance, {bend.shift, bend.rates, screen_rows(plate.screen, stripes, waves, size, within)}, process.separation.gain_compensation)
               < 0.0F;
    };
    const auto pictured = [&](const float2 point) {
        const float2 uv = picture_place(process, point);
        const auto tone = [&](const float2 at) { return separations.sample(smooth, picture_place(process, at), index / 4U)[index % 4U]; };
        const bool inside = metal::all(uv >= 0.0F && uv < 1.0F);
        return inside && (metal::is_null_texture(dots) ? screened(point, tone) : dots.sample(nearest, uv, index / 4U)[index % 4U] > 0.5F);
    };
    const auto wedged = [&](const float2 point) {
        const float2 place = (point - float2(2.0F * marks.target, half_trim.y + marks.distance)) / marks.wedge;
        const float tone = metal::floor(place.x) / float(patches - 1U);
        return marks.wedge > 0.0F && place.x >= 0.0F && place.x < float(patches) && place.y >= 0.0F && place.y < 1.0F && screened(point, [&](const float2) { return tone; });
    };
    const auto named = [&](const float2 point) {
        const float2 extent(marks.label * float(labels.get_width()) / float(labels.get_height()), marks.label);
        const float2 uv = (point - float2(marks.distance + marks.length - half_trim.x, -half_trim.y - marks.distance - marks.label)) / extent;
        return metal::all(uv >= 0.0F && uv < 1.0F) && labels.sample(smooth, uv, index).r > 0.5F;
    };
    const auto exposed = [&](const uint bit) {
        const uint column = setter.first_column + 8U * position.x + bit;
        const uint2 dot(mirrored ? columns - 1U - column : column, setter.first_row + position.y);
        const float2 point = shading::sample_position(dot) * pitch - half_trim - setter.margin;
        const bool marked = marks_edge(marks, half_trim, point) < 0.0F || wedged(point) || (marks.label > 0.0F && !metal::is_null_texture(labels) && named(point));
        return column < columns && (pictured(point) || marked) != reversed;
    };
    const uint byte = fold(Steps<8U>(), 0U, [&](const uint bit, const uint held) { return held | (uint(exposed(bit)) << (7U - bit)); });
    output.write(float4(float(byte) / 255.0F), position.xy, index);
}
