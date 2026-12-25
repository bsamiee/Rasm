#include "graphics/effects/blur.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/numerics/fourier.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler zero_texel(metal::coord::pixel, metal::address::clamp_to_zero);
constexpr constant uint diffraction_tile = shader_diffraction_tile_size;
constexpr constant uint diffraction_lines = shader_diffraction_lines_per_group;
constexpr constant float diffraction_normalization = 1.0F / float(diffraction_tile * diffraction_tile);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto diffraction_origin(const uint index, const uint width, const uint step) -> uint2 {
    const uint columns = 1U + (width - 1U) / step;
    return uint2(index % columns, index / columns) * step;
}

template <typename Load, typename Store>
static inline auto diffracted(const uint lane, const Fourier_waves storage, const float sense, const Load load, const Store store) -> void {
    const Fourier_line line{diffraction_tile, lane, diffraction_tile / uint(shader_diffraction_samples_per_lane)};
    const Fourier_waves waves = line(storage, sense, load);
    each(lane, diffraction_tile, line.lanes, [&](const uint at) { store(at, waves(at)); });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(shader_diffraction_tile_size / shader_diffraction_samples_per_lane, shader_diffraction_lines_per_group, 1)]] void diffraction_pupil_rows(
    metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> pupil [[texture(1)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[2U * diffraction_tile * diffraction_lines];
    const auto read = [&](const uint column) { return float4(pupil.read(uint2(column, element.y)).r, 0.0F, 0.0F, 0.0F); };
    const auto store = [&](const uint column, const float4 value) { output.write(float4(value.xy, 0.0F, 0.0F), uint2(column, element.y)); };
    diffracted(local.x, Fourier_line::storage(lines, diffraction_tile, local.y), 1.0F, read, store);
}

[[kernel, required_threads_per_threadgroup(shader_diffraction_tile_size / shader_diffraction_samples_per_lane, shader_diffraction_lines_per_group, 1)]] void diffraction_pupil_energy(
    metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> rows [[texture(1)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[2U * diffraction_tile * diffraction_lines];
    const uint column = metal::min(element.y, diffraction_tile / 2U);
    const auto read = [&](const uint row) { return float4(rows.read(uint2(column, row)).xy, 0.0F, 0.0F); };
    const auto store = [&](const uint row, const float4 value) {
        const auto write_bin = [&] {
            output.write(float4(metal::dot(value.xy, value.xy), 0.0F, 0.0F, 0.0F), uint2(element.y, row));
            return 0;
        };
        static_cast<void>(element.y <= diffraction_tile / 2U ? write_bin() : 0);
    };
    diffracted(local.x, Fourier_line::storage(lines, diffraction_tile, local.y), 1.0F, read, store);
}

[[kernel, required_threads_per_threadgroup(shader_diffraction_tile_size / shader_diffraction_samples_per_lane, shader_diffraction_lines_per_group, 1)]] void diffraction_psf_rows(
    metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> psf [[texture(1)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[2U * diffraction_tile * diffraction_lines];
    const int half_psf = int(psf.get_width() / 2U);
    const float3 center_peak = psf.read(uint2(uint(half_psf), uint(half_psf))).rgb;
    const float3 norm = 1.0F / metal::max(1.0F - center_peak, float3(1e-4F));
    const int dy = int(element.y) <= int(diffraction_tile / 2U) ? int(element.y) : int(element.y) - int(diffraction_tile);
    const auto read = [&](const uint column) {
        const int dx = int(column) <= int(diffraction_tile / 2U) ? int(column) : int(column) - int(diffraction_tile);
        const bool inside = metal::abs(dx) <= half_psf && metal::abs(dy) <= half_psf && (dx != 0 || dy != 0);
        const float3 rgb = inside ? psf.read(uint2(uint(dx + half_psf), uint(dy + half_psf))).rgb * norm : float3(0.0F);
        return element.z == 0U ? float4(rgb.r, 0.0F, rgb.g, 0.0F) : float4(rgb.b, 0.0F, 0.0F, 0.0F);
    };
    const auto store = [&](const uint column, const float4 value) { output.write(value, uint2(column, element.y), element.z); };
    diffracted(local.x, Fourier_line::storage(lines, diffraction_tile, local.y), 1.0F, read, store);
}

[[kernel, required_threads_per_threadgroup(shader_diffraction_tile_size / shader_diffraction_samples_per_lane, shader_diffraction_lines_per_group, 1)]] void diffraction_psf_columns(
    metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> rows [[texture(1)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[2U * diffraction_tile * diffraction_lines];
    const auto read = [&](const uint row) { return rows.read(uint2(element.y, row), element.z); };
    const auto store = [&](const uint row, const float4 value) { output.write(value * diffraction_normalization, uint2(element.y, row), element.z); };
    diffracted(local.x, Fourier_line::storage(lines, diffraction_tile, local.y), 1.0F, read, store);
}

[[kernel, required_threads_per_threadgroup(shader_diffraction_tile_size / shader_diffraction_samples_per_lane, shader_diffraction_lines_per_group, 1)]] void diffraction_image_rows(
    metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant shader_diffraction_tile& layout [[buffer(0)]],
    const uint3 group [[threadgroup_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[2U * diffraction_tile * diffraction_lines];
    const uint row_in_tile = group.y * diffraction_lines + local.y;
    const uint step = diffraction_tile - 2U * layout.support;
    const int2 origin = int2(diffraction_origin(layout.first + group.x, source.get_width(), step)) - int(layout.support);
    const auto read = [&](const uint column) {
        const float4 light = source.read(zero_texel, origin + int2(uint2(column, row_in_tile)));
        const float3 exposed = bright_light(light.rgb, layout.threshold * light.a, 0.0F);
        return group.z == 0U ? float4(exposed.r, 0.0F, exposed.g, 0.0F) : float4(exposed.b, 0.0F, 0.0F, 0.0F);
    };
    const auto store = [&](const uint column, const float4 value) { output.write(value, uint2(group.x * diffraction_tile + column, row_in_tile), group.z); };
    diffracted(local.x, Fourier_line::storage(lines, diffraction_tile, local.y), 1.0F, read, store);
}

[[kernel, required_threads_per_threadgroup(shader_diffraction_tile_size / shader_diffraction_samples_per_lane, shader_diffraction_lines_per_group, 1)]] void diffraction_convolve_columns(
    metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> input [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> spectrum [[texture(2)]],
    const uint3 group [[threadgroup_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[2U * diffraction_tile * diffraction_lines];
    const Fourier_waves storage = Fourier_line::storage(lines, diffraction_tile, local.y);
    const uint atlas_x = group.x * diffraction_lines + local.y;
    const uint col_in_tile = atlas_x % diffraction_tile;
    const uint slice = group.z;
    const auto read_in = [&](const uint row) { return input.read(uint2(atlas_x, row), slice); };
    const Fourier_line line{diffraction_tile, local.x, diffraction_tile / uint(shader_diffraction_samples_per_lane)};
    const Fourier_waves waves = line(storage, 1.0F, read_in);
    const auto mul_freq = [&](const uint row) { return complex_product(waves(row), spectrum.read(uint2(col_in_tile, row), slice)); };
    const auto store_out = [&](const uint row, const float4 value) { output.write(value, uint2(atlas_x, row), slice); };
    diffracted(local.x, waves, -1.0F, mul_freq, store_out);
}

[[kernel, required_threads_per_threadgroup(shader_diffraction_tile_size / shader_diffraction_samples_per_lane, shader_diffraction_lines_per_group, 1)]] void diffraction_image_finish(
    metal::texture2d<float, metal::access::write> destination [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> convolved [[texture(2)]],
    constant shader_diffraction_tile& layout [[buffer(0)]],
    const uint3 group [[threadgroup_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[2U * diffraction_tile * diffraction_lines];
    threadgroup float2 rg_store[diffraction_tile * diffraction_lines];
    const Fourier_waves storage = Fourier_line::storage(lines, diffraction_tile, local.y);
    threadgroup float2* const rg_line = rg_store + local.y * diffraction_tile;
    const uint half_psf = layout.support;
    const uint step = diffraction_tile - 2U * half_psf;
    const uint row_offset = group.y * diffraction_lines + local.y;
    const uint row_in_tile = metal::min(half_psf + row_offset, diffraction_tile - 1U);
    const uint atlas_x0 = group.x * diffraction_tile;
    const auto read_rg = [&](const uint column) { return convolved.read(uint2(atlas_x0 + column, row_in_tile), 0U); };
    const auto keep_rg = [&](const uint column, const float4 value) { rg_line[column] = float2(value.x, value.z); };
    diffracted(local.x, storage, -1.0F, read_rg, keep_rg);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const uint2 extent(destination.get_width(), destination.get_height());
    const uint2 origin = diffraction_origin(layout.first + group.x, extent.x, step);
    const uint y_out = origin.y + row_offset;
    const auto read_b = [&](const uint column) { return convolved.read(uint2(atlas_x0 + column, row_in_tile), 1U); };
    const auto finish = [&](const uint column, const float4 value) {
        const uint x_out = origin.x + column - half_psf;
        const bool valid = row_offset < step && column >= half_psf && column < half_psf + step && x_out < extent.x && y_out < extent.y;
        const auto write_pixel = [&] {
            const float4 center = source.read(uint2(x_out, y_out));
            const float3 halo = metal::max(float3(rg_line[column], value.x), 0.0F);
            const float3 direct = bright_light(center.rgb, layout.threshold * center.a, 0.0F);
            const float3 radiance = metal::fma(halo - direct, layout.intensity, center.rgb);
            destination.write(float4(center.a > 0.0F ? radiance : float3(0.0F), center.a), uint2(x_out, y_out));
            return 0;
        };
        static_cast<void>(valid ? write_pixel() : 0);
    };
    diffracted(local.x, storage, -1.0F, read_b, finish);
}
