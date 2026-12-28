#include <metal_stdlib>

#include "copying.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "scanning.h"
#include "variation.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto machine_field(const metal_seed_parameters seed) -> uint { return seeded(with<&metal_seed_parameters::draw>(seed, 0U)); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_copy_exposure(
    metal::texture2d<float, metal::access::write> charge [[texture(0)]], metal::texture2d<float, metal::access::sample> original [[texture(1)]], constant Photocopier& copier [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent(texture_extent(charge));
    const float texel = copier.texel_size;
    const float2 page = extent * texel;
    const float2 point = pixel_offset(position, extent) * texel;
    const float4 slip = normal_draws(int4(0), branch(seeded(copier.seed), 0U));
    const float2 shift = float2(copier.shift) + copier.shift_spread * slip.xy;
    const float2 source = rotation(-copier.skew - copier.skew_spread * slip.z) * (point - shift) / copier.enlargement;
    const float finest = metal::max(float(original.get_width()) / extent.x, float(original.get_height()) / extent.y);
    const float4 seen = page_picture(original, source / page + 0.5F, 0.29F * finest / copier.enlargement);
    const float light = metal::sqrt(metal::saturate(safe_div(luminance(seen.rgb), seen.a)));
    const float2 past = metal::max(metal::abs(source) - 0.5F * page, 0.0F);
    const float leaked = copier.lid_reach > 0.0F ? metal::exp(-metal::length(past) / copier.lid_reach) : 0.0F;
    const float covered = metal::mix(copier.open_lid * (1.0F - leaked), 1.0F - light, metal::saturate(seen.a));
    const float dirt = settled_debris(copier.glass, point, texel, branch(machine_field(copier.seed), 1U));
    charge.write(float4(metal::mix(covered, 1.0F - metal::sqrt(luminance(float3(copier.glass.color))), dirt)), position);
}

[[kernel]] void imaging_copy_toner(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> charge [[texture(1)]], constant Photocopier& copier [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent(texture_extent(output));
    const float texel = copier.texel_size;
    const float2 point = pixel_offset(position, extent) * texel;
    const float2 uv = shading::sample_position(position) / extent;
    const uint field = seeded(copier.seed);
    const auto spread = [&](const float width) { return softened(charge, uv, width / texel).x; };

    const float near = spread(copier.blur);
    const float wide = copier.starvation > 0.0F ? spread(copier.starvation_reach) : 0.0F;
    const float held = near * (1.0F - copier.starvation * wide);
    const float clumps = gradient_noise(point / copier.grain_size, branch(field, 1U)) / noise_deviation * frequency_clamp(texel / copier.grain_size);
    const Film_variation fading = copier.fading;
    const float supplied = copier.supply + fading.amount * varied(fading, point, texel, branch(field, 2U));
    const float toner = metal::saturate(0.5F + copier.contrast * (held * supplied - copier.exposure + copier.grain * clumps * metal::smoothstep(0.0F, copier.exposure, near)));

    const Boolean_model spilled{.size = 2.0F * copier.grain_size, .least = 0.25F, .spacing = copier.stray_spacing};
    const Boolean_model thick = with<&Boolean_model::spacing>(spilled, 0.5F * copier.stray_spacing);
    const Boolean_model damage{.size = 2.0F * copier.scar_size, .least = 0.25F, .spacing = copier.scar_spacing};
    const float stray = copier.stray_spacing > 0.0F ? specks(spilled, point, texel, branch(field, 3U)) : 0.0F;
    const auto thrown = [&] { return specks(thick, point, texel, branch(field, 4U)) * metal::smoothstep(0.04F, 0.2F, spread(copier.stray_reach)); };
    const float scattered = copier.stray_spacing > 0.0F && copier.stray_reach > 0.0F ? thrown() : 0.0F;
    const float turn = point.y + float(copier.seed.draw) * extent.y * texel;
    const float2 drum(point.x, turn - copier.drum_length * metal::floor(turn / copier.drum_length));
    const float scars = copier.scar_spacing > 0.0F ? specks(damage, drum, texel, branch(machine_field(copier.seed), 2U)) : 0.0F;
    const float light = (1.0F - toner) * (1.0F - metal::max3(stray, scattered, scars));
    output.write(float4(float3(light * light), 1.0F), position);
}
