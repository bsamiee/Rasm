#include "graphics/effects/environment/fire.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/spectra.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

struct Sight {
    float3 origin;
    float3 direction;
    float projection;

    static auto through(const metal_camera_parameters camera, const float2 pixel) -> Sight {
        const metal::float4x4 placed = transform(camera.view_to_world);
        const Ray view = ray(camera.lens, window_of(camera.lens), pixel);
        return {(placed * float4(view.origin, 1.0F)).xyz, metal::normalize((placed * float4(view.direction, 0.0F)).xyz), view_depth(camera.lens, metal::normalize(view.direction))};
    }

    auto reach(const metal::texture2d<float, metal::access::read> depth, const uint2 pixel, const float limit) const -> float {
        const float raw = metal::is_null_texture(depth) ? INFINITY : depth.read(pixel).r;
        return projection > 0.0F && raw > 0.0F && metal::isfinite(raw) ? metal::min(raw / projection, limit) : limit;
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void fire_spectrum(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant fire_medium& medium [[buffer(0)]]) {
    constexpr metal_spectral_quadrature visible{.shortest = 0.38F, .longest = 0.78F, .count = 200U, .offset = 0.5F, .averaging = 0.0F};
    constexpr float spacing = (visible.longest - visible.shortest) / float(visible.count);
    constexpr float nanometers = 1000.0F;
    constexpr float opaque = 100.0F;
    const uint2 index = grid_index().xy;
    const metal_thermal_emitter glowing{.temperature = medium.hottest * float(index.x) / float(fire_spectrum_temperatures - 1), .optical_depth = opaque, .absorption_exponent = 0.0F};
    const auto absorbing = [&](const Wavelengths at) {
        return medium.extinction * (1.0F - shading::channel_mean(float3(medium.albedo))) * metal::powr(photopic_wavelength / at.length, medium.exponent);
    };
    const auto chemical = [&](const Wavelengths at) {
        return shading::isotropic_phase * fold(Steps<fire_line_count>(), float4(0.0F), [&](const uint line, const float4 held) {
            const fire_line band = medium.lines[line];
            const float width = metal::max(band.width / nanometers, spacing);
            const float4 offset = (at.length - band.wavelength / nanometers) / width;
            return held + band.energy * metal::exp(-0.5F * offset * offset) / (width * metal::sqrt(math_tau));
        });
    };
    output.write(float4((index.y > 0U ? observed(visible, chemical) : observed(visible, glowing, absorbing)).light(), 1.0F), index);
}

[[kernel]] void fire_radiance(Grid_output output [[texture(0)]],
    const Grid_field quantity [[texture(1)]],
    const Grid_field reaction [[texture(2)]],
    const metal_table_texture spectrum [[texture(3)]],
    constant fire_layer& layer [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Fire fire{layer, quantity, reaction, spectrum};
    output.write(block_mean<fire_most_light_block>(Blocks::between(quantity, output),
                     index,
                     [&](const uint3 cell) {
                         const Burning_gas gas = Burning_gas::of(metal::max(quantity.read(cell), 0.0F));
                         return float4(fire.emitted(gas, metal::is_null_texture(reaction) ? 0.0F : reaction.read(cell).g), gas.soot);
                     }),
        index);
}

[[kernel]] void fire_illumination(Grid_output fluence [[texture(0)]],
    Grid_output depths [[texture(1)]],
    const Grid_field blocks [[texture(2)]],
    const Grid_field quantity [[texture(3)]],
    const Grid_field reaction [[texture(4)]],
    const metal_table_texture spectrum [[texture(5)]],
    constant fire_layer& layer [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Fire fire{layer, quantity, reaction, spectrum};
    const uint3 cells = Grid::extent(blocks);
    const float3 counts = float3(cells);
    const float3 point = float3(layer.origin) + (float3(index) + 0.5F) / float3(Grid::extent(fluence)) * fire.size();
    const float3 block = fire.size() / counts;
    const float volume = block.x * block.y * block.z;
    constexpr float box_variance = 1.0F / 12.0F;
    const float softness = box_variance * metal::length_squared(block);
    const float3 extinction = fire.extinction();
    const Steps<fire_most_block_samples> steps(layer.shadow_samples);
    const auto between = [&](const float3 from, const float3 toward, const float distance) {
        return fold(steps, 0.0F, [&](const uint at, const float held) {
            const float3 along = from + toward * distance * (float(at) + 0.5F) / float(steps.count);
            return held + blocks.sample(grid_linear, metal::clamp(fire.across(along), 0.5F / counts, 1.0F - 0.5F / counts), metal::level(0.0F)).a;
        }) * safe_div(distance, float(steps.count));
    };
    const uint count = cells.x * cells.y * cells.z;
    const uint stride = (count + fire_most_emitters - 1U) / fire_most_emitters;
    const uint first = pcg(index).x % stride;
    const float3 gathered = fold(Steps<fire_most_emitters>((count + stride - 1U) / stride), float3(0.0F), [&](const uint at, const float3 held) {
        const uint3 cell = cell_of(metal::min(at * stride + first, count - 1U), cells);
        const float3 light = blocks.read(cell).rgb;
        const auto arriving = [&] {
            const float3 offset = float3(layer.origin) + (float3(cell) + 0.5F) * block - point;
            const float distance = metal::length(offset);
            return light * metal::exp(-extinction * between(point, safe_normalize(offset), distance)) * (volume * float(stride)) / (distance * distance + softness);
        };
        return held + (metal::any(light > 0.0F) ? arriving() : float3(0.0F));
    });
    const auto buried = [&](const float3 toward) { return shading::channel_mean(fire.depth(point, toward, INFINITY, layer.shadow_samples, 0.5F)); };
    const float3 sun(layer.sun.direction);
    const float3 up(layer.up);
    fluence.write(float4(gathered, 1.0F), index);
    depths.write(float4(buried(sun), buried(-sun), buried(up), buried(-up)), index);
}

[[kernel]] void fire_volume(metal::texture2d<float, metal::access::write> radiance [[texture(0)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(1)]],
    const metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    const Grid_field quantity [[texture(3)]],
    const Grid_field reaction [[texture(4)]],
    const metal_table_texture spectrum [[texture(5)]],
    const Grid_field fluence [[texture(6)]],
    const Grid_field depths [[texture(7)]],
    constant fire_layer& layer [[buffer(0)]]) {
    constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 pixel = grid_index().xy;
    const Fire fire{layer, quantity, reaction, spectrum};
    const Sight sight = Sight::through(layer.camera, shading::sample_position(pixel));
    const shading::Ray_interval held = fire.inside(sight.origin, sight.direction);
    const shading::Ray_path path{{held.first, metal::min(held.last, sight.reach(depth, pixel, layer.reach))}};
    const float2 draws = sample_sequence(pixel, layer.frame, seeded(layer.seed))(0U).square;
    const shading::Lobed_phase phase{layer.medium.phase};
    const float3 extinction = fire.extinction();
    const float3 share = safe_div(extinction, float3(shading::channel_mean(extinction)));
    const auto stored = [&](const uint first) {
        return [=](const float3 point, const float3, const float) {
            const float4 taken = depths.sample(bounded, fire.across(point), metal::level(0.0F));
            return shading::Optical_depths{taken[first] * share, taken[first + 1U] * share};
        };
    };
    const auto flame = [&](const shading::Medium medium, const shading::Segment segment) {
        const float3 arriving = fluence.sample(bounded, fire.across(sight.origin + sight.direction * segment.place), metal::level(0.0F)).rgb;
        return medium.scattering * shading::isotropic_phase * arriving * segment.attenuated();
    };
    const auto lit = shading::combined(flame,
        shading::distant_scattering(layer.sun, phase, layer.march.octaves, sight.origin, sight.direction, stored(0U)),
        shading::dome_scattering(layer.dome, float3(layer.up), phase, sight.origin, sight.direction, stored(2U)));
    const auto media = [&](const float distance, const float) { return fire(sight.origin + sight.direction * distance); };
    const shading::Transported result = shading::transported(path, layer.march, draws, media, lit);
    radiance.write(float4(result.radiance, result.moments.x), pixel);
    transmission.write(float4(result.transmission, result.moments.y), pixel);
}

[[kernel]] void fire_haze(metal::texture2d<float, metal::access::write> deflection [[texture(0)]],
    const metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    const Grid_field quantity [[texture(3)]],
    constant fire_layer& layer [[buffer(0)]]) {
    const uint2 pixel = grid_index().xy;
    const Fire fire{layer, quantity, Grid_field(), metal_table_texture()};
    const Sight sight = Sight::through(layer.camera, shading::sample_position(pixel));
    const shading::Ray_interval held = fire.inside(sight.origin, sight.direction);
    const shading::Ray_path path{{held.first, metal::min(held.last, sight.reach(depth, pixel, layer.reach))}};
    const float3 cell = fire.size() / float3(Grid::extent(quantity));
    const auto dense = [&](const float3 point) {
        constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
        return layer.refractivity * layer.ambient_temperature / (layer.ambient_temperature + metal::max(quantity.sample(bounded, fire.across(point)).r, 0.0F));
    };
    const float3 bent = shading::marched(path, Steps<metal_march_most_samples>(layer.march.samples), layer.march.growth, 0.5F, float3(0.0F), [&](const uint, const float3 summed, const float, const float place, const float width) {
        const float3 point = sight.origin + sight.direction * place;
        return summed + width * volume_slope(cell, [&](const int3 beside) { return dense(point + float3(beside) * cell); });
    });
    const metal::float4x4 placed = transform(layer.camera.view_to_world);
    deflection.write(float4(metal::dot(bent, placed[0].xyz), metal::dot(bent, placed[1].xyz), 0.0F, 0.0F), pixel);
}
