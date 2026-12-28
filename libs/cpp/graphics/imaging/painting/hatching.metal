#include <metal_stdlib>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "hatching.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler relief_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[host_name("imaging_hatching_picture")]] [[kernel]] void hatching(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> relief [[texture(2)]],
    metal::array<metal::texture2d<float, metal::access::read>, imaging_hatch_most_layers> stripes [[texture(3)]],
    metal::array<metal::texture2d<float, metal::access::read>, imaging_hatch_most_layers> waves [[texture(19)]],
    metal::texture2d<float, metal::access::read> outlines [[texture(35)]],
    metal::array<metal::texture2d<float, metal::access::read>, imaging_hatch_most_layers> areas [[texture(36)]],
    const constant imaging_hatching& record [[buffer(0)]],
    const constant imaging_hatch_layer* const layers [[buffer(1)]]) {
    const uint2 position = grid_position();
    const float2 point = graphics::shading::sample_position(position);
    const float2 pixel = 1.0F / float2(texture_extent(output));
    const float4 color = source.read(position);
    const auto drawn = [&] {
        const float darkness = 1.0F - metal::saturate(luminance(color, float3(record.luminance)));
        const float2 shift = relief_shift(point, record, [&](const float2 at) { return relief.sample(relief_uv, at * pixel); });
        const auto rows = [&](const uint index, const imaging_hatch_layer layer) {
            const Dual<2> stray = row_stray(layer, point, 1.0F, branch(record.seed, 3U * uint(imaging_hatch_most_layers) + index));
            const auto led = [&](const float2 middle) {
                const float4 form = bilinear(waves[index], middle * pixel * float2(texture_extent(waves[index])));
                const float2 along = Orientation::led(form.xyz, record.course.hand, record.course.following).along;
                return metal::dot(along, bearing(record.course.hand)) < 0.0F ? -along : along;
            };
            const auto patched = [&] { return patched_hatching(record, layer, point, 1.0F, shift, stray.value, led); };
            const auto followed = [&] { return solved_rows(stripes[index], waves[index], point * pixel, pixel, layer.stagger, Outline_marks{outlines}); };
            const bool leads = layer.patch > 0.0F && !metal::is_null_texture(waves[index]);
            const auto alone = [&] { return leads ? patched() : straight_hatching(record, layer, point, 1.0F, shift, stray.value); };
            const Hatched_rows<> own = metal::is_null_texture(stripes[index]) ? alone() : Hatched_rows<>{followed(), {}};
            const Ruled_place place = wandered(own.rows.place, stray);
            const float2 moved(metal::dot(place.along, shift), metal::dot(place.across, shift) - layer.phase + stray.value);
            return Hatched_rows<Stripe_numbers>{{place, own.rows.strayed}, {stripes[index], waves[index], own.rows.place, moved, point * pixel, pixel, layer.stagger}, own.length};
        };
        const auto ground = [&](const uint index, const imaging_hatch_layer layer) {
            const float2 area = metal::is_null_texture(areas[index]) ? float2(1.0F) : metal::saturate(bilinear(areas[index], point * pixel * float2(texture_extent(areas[index]))).xy);
            const float swell = layer.spacing * layer.tremor_length;
            const auto trembled = [&] { return layer.tremor * area.y * gradient_noise(branch(record.seed, imaging_hatch_most_layers + index))(float2(point / swell), 1.0F / swell).value; };
            return float2(area.x, layer.tremor > 0.0F ? 1.0F + trembled() : 1.0F);
        };
        const float ink = hatched(record, [&](const uint index) { return imaging_hatch_layer(layers[index]); }, rows, shift, darkness, ground);
        return metal::mix(float4(record.paper), float4(record.ink), ink) * color.a;
    };
    output.write(color.a > 0.0F ? drawn() : color, position);
}
