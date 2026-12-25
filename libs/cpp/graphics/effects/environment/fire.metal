#include "graphics/effects/environment/fire.h"

#include "graphics/shading/geometry.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/random/sequences.h"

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

inline auto extent_cells(const Grid_field field) -> float3 { return float3(field.get_width(), field.get_height(), field.get_depth()); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void fire_spectrum(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant fire_medium& medium [[buffer(0)]]) {
    const uint2 index = grid_index().xy;
    const float temperature = medium.hottest * float(index.x) / float(fire_spectrum_temperatures - 1);
    const auto incandescent = [&](const float wavelength) {
        return medium.extinction * (1.0F - metal::dot(float3(medium.albedo), 1.0F / 3.0F)) * metal::powr(Fire::reference_wavelength / wavelength, medium.exponent) * shading::blackbody_radiance(wavelength, temperature);
    };
    const auto chemical = [&](const float wavelength) {
        return shading::isotropic_phase * fold(0U, uint(fire_line_count), 1U, 0.0F, [&](const uint line, const float held) {
            const fire_line band = medium.lines[line];
            const float offset = (wavelength - band.wavelength) / band.width;
            return held + band.energy * metal::exp(-0.5F * offset * offset) / (band.width * metal::sqrt(math_tau));
        });
    };
    output.write(float4(index.y > 0U ? shading::photometric(chemical) : temperature > 0.0F ? shading::photometric(incandescent) : float3(0.0F), 1.0F), index);
}

[[kernel]] void fire_radiance(Grid_output output [[texture(0)]],
    const Grid_field quantity [[texture(1)]],
    const Grid_field reaction [[texture(2)]],
    const metal_table_texture spectrum [[texture(3)]],
    constant fire_layer& layer [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Fire fire{layer, quantity, reaction, spectrum};
    output.write(Blocks::between(quantity, output).mean(index, [&](const uint3 cell) {
        const Burning_gas gas = Burning_gas::of(metal::max(quantity.read(cell), 0.0F));
        return float4(fire.emitted(gas, metal::is_null_texture(reaction) ? 0.0F : reaction.read(cell).g), gas.soot);
    }), index);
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
    const float3 place = (float3(index) + 0.5F) / float3(fluence.get_width(), fluence.get_height(), fluence.get_depth());
    const float3 point = float3(layer.origin) + place * fire.size();
    const float3 counts = extent_cells(blocks);
    const float3 block = fire.size() / counts;
    const float volume = block.x * block.y * block.z;
    const float softness = metal::length_squared(block) / 12.0F;
    const float3 extinction = fire.extinction();
    const uint3 cells = uint3(counts);
    const auto between = [&](const float3 from, const float3 toward, const float distance) {
        return fold(0U, layer.shadow_samples, 1U, 0.0F, [&](const uint at, const float held) {
            const float3 along = from + toward * distance * (float(at) + 0.5F) / float(layer.shadow_samples);
            return held + blocks.sample(grid_linear, metal::clamp(fire.across(along), 0.5F / counts, 1.0F - 0.5F / counts), metal::level(0.0F)).a;
        }) * distance / float(layer.shadow_samples);
    };
    const float3 gathered = fold(0U, cells.x * cells.y * cells.z, 1U, float3(0.0F), [&](const uint at, const float3 held) {
        const uint3 cell(at % cells.x, at / cells.x % cells.y, at / (cells.x * cells.y));
        const float3 light = blocks.read(cell).rgb;
        const auto arriving = [&] {
            const float3 offset = float3(layer.origin) + (float3(cell) + 0.5F) * block - point;
            const float distance = metal::length(offset);
            return light * metal::exp(-extinction * between(point, safe_normalize(offset), distance)) * volume / (distance * distance + softness);
        };
        return held + (metal::any(light > 0.0F) ? arriving() : float3(0.0F));
    });
    const auto buried = [&](const float3 toward) { return metal::dot(fire.depth(point, toward, INFINITY, layer.shadow_samples, 0.5F), 1.0F / 3.0F); };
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
    const shading::Ray_path path{{held.first, metal::min(held.last, sight.reach(depth, pixel, layer.reach))}, {0.0F, 0.0F}};
    const float2 draws = sample_sequence(pixel, layer.frame, seeded(layer.seed))(0U).square;
    const shading::Lobed_phase phase{layer.medium.phase};
    const float3 extinction = fire.extinction();
    const float3 share = extinction / metal::dot(extinction, 1.0F / 3.0F);
    const auto stored = [&](const uint first) {
        return [=](const float3 point, const float3, const float) {
            const float4 taken = depths.sample(bounded, fire.across(point), metal::level(0.0F));
            return shading::Optical_depths{taken[first] * share, taken[first + 1U] * share, 1.0F, 1.0F};
        };
    };
    const auto flame = [&](const shading::Medium medium, const shading::Segment segment) {
        const float3 arriving = fluence.sample(bounded, fire.across(sight.origin + sight.direction * segment.place), metal::level(0.0F)).rgb;
        return medium.scattering * shading::isotropic_phase * arriving * (segment.width * shading::survival_integral(segment.depth, segment.transmission));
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
    const float limit = metal::min(held.last, sight.reach(depth, pixel, layer.reach));
    const float width = metal::max(limit - held.first, 0.0F) / float(layer.march.samples);
    const float3 cell = fire.size() / extent_cells(quantity);
    const auto dense = [&](const float3 point) {
        constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
        return layer.refractivity * layer.ambient_temperature / (layer.ambient_temperature + metal::max(quantity.sample(bounded, fire.across(point)).r, 0.0F));
    };
    const float3 bent = fold(0U, layer.march.samples, 1U, float3(0.0F), [&](const uint index, const float3 summed) {
        const float3 point = sight.origin + sight.direction * (held.first + (float(index) + 0.5F) * width);
        const auto slope = [&](const uint axis) {
            const float3 step = float3(axis_unit(axis)) * cell;
            return (dense(point + step) - dense(point - step)) / (2.0F * cell[axis]);
        };
        return summed + width * along_axes(slope);
    });
    const metal::float4x4 placed = transform(layer.camera.view_to_world);
    deflection.write(float4(metal::dot(bent, placed[0].xyz), metal::dot(bent, placed[1].xyz), 0.0F, 0.0F), pixel);
}
