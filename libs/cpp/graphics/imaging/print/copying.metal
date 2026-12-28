#include <metal_stdlib>

#include "copying.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "paper.h"
#include "variation.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
constexpr constant float pixel_deviation = 0.29F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Open_page {
    float spine;
    float rise;
    float reach;

    auto height(const float across) const -> float {
        const float share = metal::abs(across - spine) / reach;
        return rise * share * metal::exp(1.0F - share);
    }

    auto slope(const float across) const -> float {
        const float share = metal::abs(across - spine) / reach;
        return metal::copysign(rise / reach * (1.0F - share) * metal::exp(1.0F - share), across - spine);
    }

    auto flattened(const float across) const -> float {
        constexpr uint steps = 12U;
        constexpr float settled = 6.0F;
        const float away = metal::abs(across - spine);
        const float curved = metal::min(away, settled * reach);
        const float longer = fold(Steps<steps>(), 0.0F, [&](const uint step, const float held) {
            const float rate = slope(spine + (float(step) + 0.5F) / float(steps) * curved);
            return held + rate * rate / (metal::sqrt(1.0F + rate * rate) + 1.0F);
        });
        return spine + metal::copysign(away + longer * curved / float(steps), across - spine);
    }

    auto open(const float across, const float height_here) const -> float2 {
        const float share = metal::abs(across - spine) / reach;
        const float above = metal::max(rise - height_here, 0.0F) / reach;
        const float far = above / (share + 1.0F);
        const float near = share < 1.0F ? above / metal::max(1.0F - share, 0x1p-6F) : 0.0F;
        const float inner = share < 1.0F ? far : metal::max(far, above / metal::max(share - 1.0F, 0x1p-6F));
        return across < spine ? float2(near, inner) : float2(inner, near);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto machine_field(const metal_seed_parameters seed) -> uint { return seeded(with<&metal_seed_parameters::draw>(seed, 0U)); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SCANNER]

[[kernel]] void imaging_scan(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> sheet [[texture(1)]],
    metal::texture2d<float, metal::access::sample> relief [[texture(2)]],
    const device Imaging_scan& scan [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float texel = scan.texel_size;
    const float2 point = pixel_offset(position, float2(texture_extent(output))) * texel;
    const uint field = seeded(scan.seed);
    const uint machine = machine_field(scan.seed);
    const auto keyed = [&](const float row) {
        const device Scan_key* const keys = reinterpret_cast<const device Scan_key*>(&scan + 1);
        const auto posed = [&](const uint index) { return float4(float2(keys[index].slip), keys[index].turn, keys[index].travel); };
        return fold(Steps<scan_key_limit>(scan.key_count), float3(0.0F), [&](const uint index, const float3 held) {
            const float4 next = posed(index);
            const float4 last = posed(metal::max(index, 1U) - 1U);
            return index == 0U || row >= last.w ? metal::mix(last.xyz, next.xyz, metal::smoothstep(0.0F, 1.0F, safe_div(row - last.w, next.w - last.w))) : held;
        });
    };
    const float3 pose = keyed(point.y);
    const metal::float2x2 straightened = rotation(-scan.skew - pose.z);

    const float from_spine = point.x - scan.spine * float2(scan.size).x;
    const float reach = metal::abs(from_spine) / scan.gutter_reach;
    const float lifted = scan.gutter * metal::exp(-reach * reach);
    const float rise = -2.0F * from_spine / (scan.gutter_reach * scan.gutter_reach) * lifted;
    const float hidden = 0.5F * scan.gutter * scan.gutter / scan.gutter_reach * metal::copysign(metal::saturate(reach), from_spine);

    const bool wavers = scan.drag > 0.0F || scan.sway > 0.0F;
    const auto slipped = [&](const float row) {
        const auto drift = [&](const uint axis) { return gradient_noise(row / scan.drag_length, branch(field, 11U + axis)); };
        return keyed(row).xy + (wavers ? float2(scan.sway, scan.drag) * float2(drift(0U), drift(1U)) : float2(0.0F));
    };
    const auto placed = [&](const float side) {
        const float row = point.y + side * (wavers || scan.key_count > 0U ? scan.split : 0.0F);
        return (straightened * (point + float2(hidden, 0.0F) - side * float2(scan.fringe) + slipped(row))) / float2(scan.size) + 0.5F;
    };
    const float2 middle = placed(0.0F);
    const float4 form = metal::is_null_texture(relief) ? float4(0.0F) : relief.sample(smooth, middle);
    const float height = lifted + metal::max(-form.x, 0.0F);
    const float2 finest = float2(texture_extent(sheet)) / float2(scan.size);
    const float blur = metal::length(float2(pixel_deviation * texel, scan.focus * height)) * metal::max(finest.x, finest.y);
    const auto seen = [&](const float2 at) { return page_picture(sheet, at, blur); };
    const auto parted = [&] {
        const float4 center = seen(middle);
        return float4(seen(placed(-1.0F)).r, center.g, seen(placed(1.0F)).b, center.a);
    };
    const float4 paper = metal::any(placed(1.0F) != middle) ? parted() : seen(middle);

    const float2 slope = float2(rise, 0.0F) + metal::transpose(straightened) * form.yz;
    const float level = metal::rsqrt(1.0F + metal::length_squared(slope));
    const float leaning = metal::tan(scan.lamp_lean);
    const float2 sides = metal::max(1.0F + float2(-1.0F, 1.0F) * leaning * slope.y, 0.0F) * level;
    const float shaded = (sides.x + scan.lamp_return * sides.y) / (1.0F + scan.lamp_return) * (1.0F - 0.5F * metal::saturate(-rise));
    const float falloff = 1.0F / (1.0F + metal::pow(height / scan.lamp, 2.0F));
    const float2 past = metal::abs(straightened * point) - 0.5F * float2(scan.size);
    const float beside = metal::max(metal::max(past.x, past.y), 0.0F);
    const float shadow = scan.lift > 0.0F ? 1.0F - scan.shadow * metal::exp(-beside / scan.lift) : 1.0F;
    const float3 surface = paper.rgb * (falloff * shaded) + (1.0F - paper.a) * float3(scan.lid) * shadow;

    const auto line = [&](const float at, const float width, const uint stream) {
        return fbm(branch(machine, stream), {.detail = 2.0F, .roughness = 1.0F, .lacunarity = 4.0F})(at / width, texel / width).value;
    };
    const float gain = metal::exp(scan.streaks * line(point.x, scan.streak_width, 1U) + scan.banding * line(point.y, scan.drag_length, 5U));
    const float dirt = settled_debris(scan.debris, point, texel, field);
    const auto smeared = [&] {
        const Film_variation wipes = scan.wipes;
        const float2 arc = 0.25F * wipes.length * swell(point, float2(wipes.length), 0.0F, branch(field, 14U)).slope * wipes.length;
        const float patch = metal::saturate(swell(point, float2(0.5F * wipes.length), 0.0F, branch(field, 16U)).value);
        return wipes.amount * patch * metal::max(0.0F, varied(wipes, point + arc, texel, branch(field, 15U)));
    };
    const float smear = scan.wipes.amount > 0.0F ? smeared() : 0.0F;
    const float3 light = metal::mix((surface + float3(scan.veil)) * gain + smear, float3(scan.debris.color), dirt);
    output.write(float4(metal::max((light - scan.black) / (scan.white - scan.black), 0.0F), 1.0F), position);
}

// --- [PHOTOGRAPH]

[[kernel]] void imaging_page_photograph(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> sheet [[texture(1)]],
    metal::texture2d<float, metal::access::sample> relief [[texture(2)]],
    constant Imaging_page_photograph& photograph [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const Open_page page{photograph.spine * float2(photograph.size).x, photograph.rise, metal::max(photograph.reach, FLT_EPSILON)};
    const Sheet_light light = photograph.light;
    const Page_shadow shade = photograph.shadow;

    const float2 lean = metal::sin(photograph.tilt) * bearing(photograph.turn);
    const float3 raised(lean, metal::cos(photograph.tilt));
    const metal::float3x3 frame = shading::basis(raised, float3(bearing(photograph.roll), 0.0F));
    const float angle = 2.0F * metal::tan(0.5F * photograph.view) / metal::max(extent.x, extent.y);
    const float2 offset = pixel_offset(position, extent) * angle;
    const float3 ray = safe_normalize(frame * float3(offset, -1.0F));
    const float3 lens = float3(float2(photograph.aim), 0.0F) + photograph.distance * raised;

    constexpr uint marches = 14U;
    constexpr uint halvings = 7U;
    constexpr float grazing = -0.02F;
    const bool falls = ray.z < grazing;
    const float2 span = falls ? (float2(page.rise, 0.0F) - lens.z) / ray.z : float2(0.0F);
    const auto above = [&](const float along) {
        const float3 at = lens + along * ray;
        return at.z - page.height(at.x);
    };
    const float stride = (span.y - span.x) / float(marches);
    const float3 crossed = fold(Steps<marches>(page.rise > 0.0F ? marches : 0U), float3(span.x, span.y, 0.0F), [&](const uint step, const float3 held) {
        const float next = span.x + stride * float(step + 1U);
        return held.z > 0.0F ? held : above(next) <= 0.0F ? float3(next - stride, next, 1.0F) : float3(next, span.y, 0.0F);
    });
    const float2 bracket = fold(Steps<halvings>(page.rise > 0.0F ? halvings : 0U), crossed.xy, [&](const uint, const float2 held) {
        const float middle = 0.5F * (held.x + held.y);
        return above(middle) > 0.0F ? float2(middle, held.y) : float2(held.x, middle);
    });
    const float traveled = page.rise > 0.0F ? 0.5F * (bracket.x + bracket.y) : span.y;
    const float3 hit = lens + traveled * ray;

    const float bend = page.slope(hit.x);
    const float2 flat(page.flattened(hit.x), hit.y);
    const float2 size(photograph.size);
    const float2 uv = flat / size + 0.5F;
    const float3 across = float3(1.0F, 0.0F, bend) * metal::rsqrt(1.0F + bend * bend);
    const float3 normal = float3(-across.z, 0.0F, across.x);
    const float facing = metal::max(-metal::dot(normal, ray), 0.05F);
    const float2 swept = safe_normalize(float2(metal::dot(ray, across), ray.y));
    const float pixel = traveled * angle * metal::length(float3(offset, 1.0F));
    const float out_of_focus = photograph.focus * metal::abs(traveled * -metal::dot(ray, raised) - photograph.distance);
    const float width = metal::length(float2(pixel_deviation * pixel, out_of_focus));
    const float2 finest = float2(texture_extent(sheet)) / size;
    const float base = metal::max(finest.x, finest.y);
    constexpr uint taps = 4U;
    constexpr float box = 3.4641016F;
    const float stretch = width / facing;
    const float count = facing < 0.8F ? float(taps) : 1.0F;
    const float spread = count > 1.0F ? metal::max(width, 0.5F * box * stretch / count) : width;
    const float4 picture = fold(Steps<taps>(count), float4(0.0F), [&](const uint tap, const float4 held) {
        const float place = ((float(tap) + 0.5F) / count - 0.5F) * box * stretch;
        return held + page_picture(sheet, uv + place * swept / size, spread * base) / count;
    });
    const float4 form = metal::is_null_texture(relief) ? float4(0.0F) : relief.sample(smooth, uv);

    const float3 lamp = light.direction();
    const float2 horizon = page.rise > 0.0F ? page.open(hit.x, hit.z) : float2(0.0F);
    const float sky = 0.5F * (metal::rsqrt(1.0F + horizon.x * horizon.x) + metal::rsqrt(1.0F + horizon.y * horizon.y));
    const float hidden = metal::atan(lamp.x < 0.0F ? horizon.x : horizon.y) - metal::precise::atan2(lamp.z, metal::abs(lamp.x));
    const float past_hump = normal_survival(hidden / metal::max(0.5F * light.spread, 0.01F));
    const auto covered = [&] {
        const float climb = metal::max(shade.height - hit.z, 0.0F) / lamp.z;
        const float2 at = rotation(-shade.turn) * (hit.xy + climb * lamp.xy - float2(shade.center));
        const float distance = rounded_box(0.5F * float2(shade.size), metal::min(shade.corner, 0.5F * metal::min(shade.size[0], shade.size[1])))(at.x, at.y).distance;
        return shade.darkness * normal_survival(distance / metal::max(0.5F * light.spread * climb, pixel));
    };
    const float lit = past_hump * (1.0F - (shade.size[0] > 0.0F ? covered() : 0.0F));
    const float2 slope = float2(bend, 0.0F) + form.yz;
    const float3 body = picture.rgb + (1.0F - picture.a) * float3(photograph.ground);
    const float open = metal::mix(1.0F, sky, picture.a);
    const auto surround = [&] { return body * light.shade(slope * picture.a, lit, open); };
    output.write(float4(falls ? surround() : float3(photograph.ground) * light.ambient, 1.0F), position);
}

// --- [COPIER]

[[kernel]] void imaging_copy_exposure(
    metal::texture2d<float, metal::access::write> charge [[texture(0)]], metal::texture2d<float, metal::access::sample> original [[texture(1)]], constant Photocopier& copier [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(charge));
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

[[kernel]] void imaging_copy_toner(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::write> laid [[texture(1)]],
    metal::texture2d<float, metal::access::sample> charge [[texture(2)]],
    constant Photocopier& copier [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(charge));
    const float texel = copier.texel_size;
    const float2 point = pixel_offset(position, extent) * texel;
    const float2 uv = shading::sample_position(position) / extent;
    const uint field = seeded(copier.seed);
    const auto spread = [&](const float width) { return softened(charge, uv, width / texel).x; };

    const float near = spread(copier.blur);
    const float wide = copier.starvation > 0.0F ? spread(copier.starvation_reach) : 0.0F;
    const float held = near * (1.0F - copier.starvation * wide);
    const float clumps = gradient_noise(branch(field, 1U))(point / copier.grain_size, texel / copier.grain_size).value;
    const Film_variation fading = copier.fading;
    const float supplied = copier.supply + fading.amount * varied(fading, point, texel, branch(field, 2U));
    const float toner = metal::saturate(0.5F + copier.contrast * (held * supplied - copier.exposure + copier.grain * clumps * metal::smoothstep(0.0F, copier.exposure, near)));

    const float stray = scattered(copier.stray, point, texel, branch(field, 3U)).covered;
    const auto thrown = [&] {
        const Scattered_marks thick = with<&Scattered_marks::spacing>(copier.stray, 0.5F * copier.stray.spacing);
        return scattered(thick, point, texel, branch(field, 4U)).covered * metal::smoothstep(0.04F, 0.2F, spread(copier.stray_reach));
    };
    const float gathered = copier.stray.spacing > 0.0F && copier.stray_reach > 0.0F ? thrown() : 0.0F;
    const float turn = point.y + float(copier.seed.draw) * extent.y * texel;
    const float2 drum(point.x, turn - copier.drum_length * metal::floor(turn / copier.drum_length));
    const float scars = scattered(copier.scars, drum, texel, branch(machine_field(copier.seed), 2U)).covered;
    const float light = (1.0F - toner) * (1.0F - metal::max3(stray, gathered, scars));
    const float bare = light * light;
    const auto covered = [&](const uint plane) { laid.write(float4(1.0F - bare, 0.0F, 0.0F, 0.0F), position, plane); };
    write_bound(output, float4(float3(bare), 1.0F), position);
    metal::is_null_texture(laid) ? void() : (covered(0U), covered(1U));
}
