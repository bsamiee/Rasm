#include "graphics/imaging/optics/maps.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void warped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* const buffer [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint samples = reinterpret_cast<const device Warped_parameters*>(buffer)->samples;
    const uint2 position = grid_position(within, origin);
    const float2 pixel = float2(position) + 0.5F;
    const float2 destination = float2(output.get_width(), output.get_height());
    const float2 source = float2(input.get_width(), input.get_height());
    const auto weighed = [&](const device uchar* const record, const device uchar* const next) -> metal::float2x4 {
        const float4 gains = float4(parameters_of<Warp_sample_parameters>(record).gains);
        const bool4 active = gains != 0.0F;
        const auto contribution = [&] {
            const Traced at = mapped(payload_after<Warp_sample_parameters>(record), next, pixel, destination, source);
            return at.coverage > 0.0F ? gains * at.coverage * sampled_associated(input, at.point, at.map.sampling, at.map.reach, at.map.across, at.map.down) : float4(0.0F);
        };
        const float4 weighted = metal::any(active) ? metal::select(float4(0.0F), contribution(), active) : float4(0.0F);
        return metal::float2x4(weighted, gains);
    };
    const auto gathered = [&](const auto& self, const metal::float2x4 held, const device uchar* const record, const uint index) -> float4 {
        if (index < samples) {
            const device uchar* const next = next_record(record);
            [[clang::musttail]] return self(self, held + weighed(record, next), next, index + 1U);
        }
        const bool4 empty = held[1] == 0.0F;
        return metal::select(held[0] / metal::select(held[1], float4(1.0F), empty), float4(0.0F), empty);
    };
    output.write(gathered(gathered, metal::float2x4(0.0F), step_after<Warped_parameters>(buffer), 0U), position);
}

[[kernel]] void st_map(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device uchar* const buffer [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const St_map_parameters parameters = *reinterpret_cast<const device St_map_parameters*>(buffer);
    const uint2 position = grid_position(within, origin);
    const float2 source = float2(parameters.width, parameters.height);
    const device uchar* const maps = step_after<St_map_parameters>(buffer);
    const Traced at = mapped(maps + sizeof(rasm_metal_step_header), next_record(maps), float2(position) + 0.5F, float2(output.get_width(), output.get_height()), source);
    output.write(float4(at.point.x / source.x, 1.0F - at.point.y / source.y, at.coverage, at.coverage), position);
}

[[kernel]] void fitted_edges(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Fitted_edges& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const rasm_metal_projection_parameters lens = parameters.lens;
    const float2 extent = extent_of(lens);
    const float along = float(position.x);
    const float2 pixel = metal::select(float2(along), float2(position.y & 1U) * extent, bool2(position.y < 2U, position.y > 1U));
    const float2 normalized = to_window(lens, window_of(lens), pixel) * float2(1.0F, -1.0F);
    const Optional<float2> point = lens.has_distortion != 0 ? undistorted(lens.distortion, normalized) : Optional<float2>{normalized, true};
    output.write(metal::all(pixel <= extent) && point.has_value ? float4(point.value, -point.value) : float4(INFINITY), position);
}
