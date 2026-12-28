#include <metal_stdlib>

#include "copying.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/camera.h"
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

// --- [VALUES] --------------------------------------------------------------------------

constant bool charging [[function_constant(scan_constant_charging)]];

namespace {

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

static inline auto softened(const metal::texture2d<float, metal::access::sample> picture, const float2 uv, const float deviation) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::filter::linear, metal::mip_filter::nearest, metal::address::clamp_to_edge);
    constexpr float spline = 1.0F / 3.0F;
    const float variance = deviation * deviation;
    const float level = metal::min(cubic_bspline_level(variance, imaging_downsample_variance), float(picture.get_num_mip_levels() - 1U));
    const auto smoothed = [&](const float held) {
        const float2 size = float2(texture_extent(picture, uint(held)));
        return cubic_bspline_taps([&](const float2 at, const float weight) { return picture.sample(linear, at / size, metal::level(held)) * weight; }, uv * size - 0.5F, bool2(true));
    };
    const float finer = metal::floor(level);
    const float share = variance < spline ? variance / spline : level - finer;
    const float4 near = variance < spline ? picture.sample(linear, uv, metal::level(0.0F)) : smoothed(finer);
    return share > 0.0F ? metal::mix(near, smoothed(variance < spline ? 0.0F : finer + 1.0F), share) : near;
}

static inline auto settled_debris(const Scan_debris debris, const float2 point, const float texel, const uint field) -> float {
    const auto settled = [&](const Scattered_marks marks, const uint stream) { return scattered(marks, point, texel, branch(field, stream)).covered; };
    return metal::max3(settled(debris.dust, 9U), settled(debris.hairs, 10U), settled(debris.flakes, 17U));
}

static inline auto page_picture(const metal::texture2d<float, metal::access::sample> picture, const float2 uv, const float deviation) -> float4 {
    const float2 past = (metal::abs(uv - 0.5F) - 0.5F) * float2(texture_extent(picture));
    const float width = metal::max(deviation, pixel_deviation);
    return metal::all(past < 4.0F * width) ? softened(picture, uv, deviation) * (normal_survival(past.x / width) * normal_survival(past.y / width)) : float4(0.0F);
}

static inline auto machine_field(const metal_seed_parameters seed) -> uint { return seeded(with<&metal_seed_parameters::draw, &metal_seed_parameters::stream>(seed, 0U, 0U)); }

static inline auto glass_field(const metal_seed_parameters seed) -> uint { return seeded(with<&metal_seed_parameters::draw>(seed, 0U)); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SCANNER]

[[kernel]] void imaging_scan(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> sheet [[texture(1)]],
    metal::texture2d<float, metal::access::sample> relief [[texture(2)]],
    const device Imaging_scan& scan [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float texel = scan.texel_size / scan.enlargement;
    const float2 point = pixel_offset(position, float2(texture_extent(output))) * texel;
    const uint field = seeded(scan.seed);
    const uint machine = machine_field(scan.seed);
    const uint glass = glass_field(scan.seed);
    const float4 stray = normal_draws(int4(0), branch(field, 0U));
    const float2 beside = point - float2(scan.shift) - scan.shift_spread * stray.xy;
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
    const metal::float2x2 straightened = rotation(-scan.skew - scan.skew_spread * stray.z - pose.z);

    const float from_spine = beside.x - scan.spine * float2(scan.size).x;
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
        return (straightened * (beside + float2(hidden, 0.0F) - side * float2(scan.fringe) + slipped(row))) / float2(scan.size) + 0.5F;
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
    const float2 past = metal::abs(straightened * beside) - 0.5F * float2(scan.size);
    const float away = metal::max(metal::max(past.x, past.y), 0.0F);
    const float rim = scan.lift > 0.0F ? metal::exp(-away / scan.lift) : 0.0F;
    const float3 lid = float3(scan.lid) * (1.0F - metal::max(scan.shadow, 0.0F) * rim) + metal::max(-scan.shadow, 0.0F) * rim;
    const float3 surface = paper.rgb * (falloff * shaded) + (1.0F - paper.a) * lid;

    const auto line = [&](const float at, const float width, const uint stream) {
        return fbm(branch(machine, stream), {.detail = 2.0F, .roughness = 1.0F, .lacunarity = 4.0F})(at / width, texel / width).value;
    };
    const float gain = metal::exp(scan.streaks * line(point.x, scan.streak_width, 1U) + scan.banding * line(point.y, scan.drag_length, 5U));
    const float dirt = settled_debris(scan.debris, point, texel, glass);
    const auto smeared = [&] {
        const Film_variation wipes = scan.wipes;
        const float2 arc = 0.25F * wipes.length * swell(point, float2(wipes.length), 0.0F, branch(glass, 14U)).slope * wipes.length;
        const float patch = metal::saturate(swell(point, float2(0.5F * wipes.length), 0.0F, branch(glass, 16U)).value);
        return wipes.amount * patch * metal::max(0.0F, varied(wipes, point + arc, texel, branch(glass, 15U)));
    };
    const float smear = scan.wipes.amount > 0.0F ? smeared() : 0.0F;
    const float3 light = metal::mix((surface + float3(scan.veil)) * gain + smear, float3(scan.debris.color), dirt);
    const float3 recorded = metal::max((light - scan.black) / (scan.white - scan.black), 0.0F);
    output.write(charging ? float4(1.0F - metal::sqrt(metal::saturate(luminance(recorded)))) : float4(recorded, 1.0F), position);
}

// --- [PHOTOGRAPH]

[[kernel]] void imaging_page_photograph(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> sheet [[texture(1)]],
    metal::texture2d<float, metal::access::sample> relief [[texture(2)]],
    metal::texture2d<float, metal::access::sample> specular [[texture(3)]],
    metal::texture2d<float, metal::access::sample> transmission [[texture(4)]],
    metal::texture2d<float, metal::access::read> highest [[texture(5)]],
    constant Imaging_page_photograph& photograph [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 spot = shading::sample_position(position);
    const Open_page page{photograph.spine * float2(photograph.size).x, photograph.rise, metal::max(photograph.reach, FLT_EPSILON)};
    const Sheet_light light = photograph.light;
    const Page_shadow shade = photograph.shadow;
    const Lens glass{photograph.projection, photograph.focus, {}, {}, {}};

    constexpr float3 downward(1.0F, -1.0F, 1.0F);
    const float2 lean = metal::sin(photograph.tilt) * bearing(photograph.turn);
    const float3 raised(lean, metal::cos(photograph.tilt));
    const metal::float3x3 frame = shading::basis(raised, float3(bearing(photograph.roll), 0.0F));
    const Ray sight = view_ray(glass.projection, spot);
    const float3 ray = frame * (sight.direction * downward);
    const float3 lens = float3(float2(photograph.aim), 0.0F) + photograph.distance * raised + frame * (sight.origin * downward);
    const auto turned = [&](const float2 step) { return metal::length(direction(glass.projection, spot + step) - sight.direction); };
    const bool parallel = glass.projection.kind == shading_camera_projection_orthographic;
    const float angle = parallel ? 0.0F : metal::max(turned(float2(1.0F, 0.0F)), turned(float2(0.0F, 1.0F)));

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
    const float pixel = parallel ? float2(glass.projection.size).y / float(glass.projection.height) : traveled * angle;
    const float depth = traveled * view_depth(glass.projection, sight.direction);
    const float blur = 0.5F * lens_spread(glass.focus) * metal::abs(glass.sharp(spot) - 1.0F / depth) * float(glass.projection.height);
    const float width = pixel * metal::length(float2(pixel_deviation, blur));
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
    const auto shown = [&](const metal::texture2d<float, metal::access::sample> plane) { return metal::is_null_texture(plane) ? float4(0.0F) : softened(plane, uv, spread * base); };
    const float4 form = shown(relief);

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
    const auto rise = [&](const float2 step) {
        const float4 there = relief.sample(smooth, uv + step / float2(texture_extent(relief)));
        return there.w * (there.x - form.x);
    };
    const float folded = metal::is_null_texture(highest) ? 1.0F : light.reaching(rise, highest.read(uint2(0U)).x - form.x, 1.0F / base);
    const float lit = past_hump * folded * (1.0F - (shade.size[0] > 0.0F ? covered() : 0.0F));
    const float2 slope = picture.a * (float2(bend, 0.0F) + form.yz);
    const float3 body = picture.rgb + (1.0F - picture.a) * float3(photograph.ground);
    const float open = metal::mix(1.0F, sky, picture.a);
    const auto mirrored = [&] { return light(body, slope, shown(specular) * float4(float3(picture.a), 1.0F), shown(transmission) * picture.a, lit, open, -ray); };
    const auto surround = [&] { return metal::is_null_texture(specular) ? body * light.shade(slope, lit, open) : mirrored(); };
    output.write(float4(falls ? surround() : float3(photograph.ground) * light.ambient, 1.0F), position);
}

// --- [COPIER]

[[kernel]] void imaging_copy_toner(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> charge [[texture(1)]],
    constant Photocopier& copier [[buffer(0)]],
    constant Imaging_scan& scan [[buffer(1)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(charge));
    const float texel = scan.texel_size;
    const float2 point = pixel_offset(position, extent) * texel;
    const float2 uv = shading::sample_position(position) / extent;
    const uint field = seeded(scan.seed);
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
    const float turn = point.y + float(scan.seed.draw) * extent.y * texel;
    const float2 drum(point.x, turn - copier.drum_length * metal::floor(turn / copier.drum_length));
    const float scars = scattered(copier.scars, drum, texel, branch(machine_field(scan.seed), 2U)).covered;
    const float light = (1.0F - toner) * (1.0F - metal::max3(stray, gathered, scars));
    output.write(float4(float3(light * light), 1.0F), position);
}
