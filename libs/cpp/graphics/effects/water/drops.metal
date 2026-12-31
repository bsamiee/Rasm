#include "graphics/effects/seen_scene.h"
#include "graphics/effects/storm.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

#include "drops.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float touching = 0.85F;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto half_width(const constant effect_drops_frame& frame, const float volume) -> float { return metal::powr(metal::max(volume, 0.0F) / frame.shape, 1.0F / 3.0F); }

static inline auto film_left(const constant effect_drops_frame& frame, const float width, const float speed) -> float {
    return 0.9F * width * metal::powr(frame.drops.viscosity / frame.drops.tension * speed, 2.0F / 3.0F);
}

static inline auto pane_point(const constant effect_drops_frame& frame, const uint2 position, const uint2 extent) -> float2 {
    const float4 placed(frame.placed);
    return (placed.xy + placed.zw * graphics::shading::sample_position(position) / float2(extent)) * float2(frame.drops.size);
}

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_near(
    const constant effect_drops_frame& frame, const device uint* const starts, const device uint2* const sorted, const float2 at, const State start, const Step step) -> State {
    const int2 home = int2(metal::floor(at / frame.cell));
    const int2 last(int(frame.across) - 1, int(frame.down) - 1);
    const int2 low = metal::clamp(home - 1, 0, last);
    const int2 high = metal::clamp(home + 1, 0, last);
    return fold(Steps<3U>(uint(high.y - low.y + 1)), start, [&](const uint row, const State held) {
        const uint first = (uint(low.y) + row) * frame.across;
        const uint begin = starts[first + uint(low.x)];
        const uint end = starts[first + uint(high.x) + 1U];
        return fold(Steps<effect_drops_most>(end - begin), held, [&](const uint index, const State found) { return step(sorted[begin + index].y, found); });
    });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [DROPS]

[[kernel]] void effect_drops_moved(device effect_drop* const moved [[buffer(0)]],
    device uint2* const cells [[buffer(1)]],
    const device effect_drop* const before [[buffer(2)]],
    constant effect_drops_frame& frame [[buffer(3)]],
    constant effect_drops_stroke* const strokes [[buffer(4)]]) {
    constexpr float micrometer = 1.0e-6F;
    constexpr float kept_of_splash = 0.5F;
    constexpr float smallest = 2.0e-5F;
    const uint index = grid_index().x;
    const float2 size(frame.drops.size);
    const auto resting = [&](const float2 at, const float volume) { return effect_drop{packed_float2(at), packed_float2(0.0F), volume, 0.0F}; };
    const auto struck = [&] {
        const float4 draw = unit_draws(int4(int(index), 0, 0, 0), frame.key);
        const float width = frame.finest - frame.mean_excess * metal::log(1.0F - draw.z);
        return resting(draw.xy * size, kept_of_splash * M_PI_F / 6.0F * width * width * width);
    };
    const auto standing = [&] {
        constexpr float mean_square = 0.3F;
        const float4 draw = unit_draws(int4(int(index), 0, 0, 0), branch(frame.drops.seed, 1U));
        const float count = frame.drops.start * size.x * size.y / (M_PI_F * mean_square * frame.standing * frame.standing);
        const float width = frame.standing * metal::mix(0.25F, 1.0F, draw.z * draw.z);
        return resting(draw.xy * size, float(index) < count ? frame.shape * width * width * width : 0.0F);
    };
    const effect_drop rested = frame.restarted != 0U ? standing() : before[index];
    const effect_drop drop = rested.volume <= 0.0F && frame.drops.capacity - index <= frame.arrivals ? struck() : rested;
    const auto stepped = [&] {
        constexpr float settling = 0.05F;
        constexpr float moving_hold = 0.7F;
        constexpr float roughness = 0.003F;
        const float2 at(drop.at);
        const float wide = half_width(frame, drop.volume);
        const float area = M_PI_F * wide * wide;
        const float grown = metal::max(drop.volume + area * (metal::max(frame.settled, 0.0F) * micrometer - frame.dried), 0.0F);
        const float2 pushed = float2(frame.pull) + float2(frame.blown) / metal::max(wide, smallest);
        const float strength = metal::length(pushed);
        const float net = grown * strength - frame.held * wide * (drop.speed > 0.0F ? moving_hold : 1.0F);
        const float fastest = 0.5F * frame.cell / metal::max(frame.elapsed, FLT_MIN);
        const float wanted = metal::min(safe_div(metal::max(net, 0.0F), frame.drag * wide), fastest);
        const float speed = wanted > 0.0F ? metal::mix(drop.speed, wanted, -expm1(-frame.elapsed / settling)) : 0.0F;
        const float turned = unit_draws(int4(int2(metal::floor(at / roughness)), 0, 0), branch(frame.drops.seed, 2U)).x - 0.5F;
        const float2 step = rotation(turned) * safe_normalize(pushed) * (speed * frame.elapsed);
        const float2 next = at + step;
        const float lost = 2.0F * wide * film_left(frame, wide, speed) * metal::length(step);
        const float wiped = fold(Steps<effect_drops_most_strokes>(frame.strokes), 1.0F, [&](const uint each, const float held) {
            const constant effect_drops_stroke& stroke = strokes[each];
            return metal::length(segment_offset(next, float2(stroke.from), float2(stroke.to))) < 0.5F * stroke.width ? held * (1.0F - stroke.wiped) : held;
        });
        const float volume = metal::max(grown - lost, 0.5F * grown) * wiped;
        const bool stays = half_width(frame, volume) > smallest && metal::all(next > -wide && next < size + wide);
        return effect_drop{packed_float2(next), packed_float2(step), stays ? volume : 0.0F, speed};
    };
    const effect_drop found = drop.volume > 0.0F && (frame.restarted != 0U || frame.elapsed > 0.0F) ? stepped() : drop;
    const uint2 cell = uint2(metal::clamp(int2(metal::floor(float2(found.at) / frame.cell)), 0, int2(int(frame.across) - 1, int(frame.down) - 1)));
    moved[index] = found;
    cells[index] = uint2(found.volume > 0.0F ? cell.y * frame.across + cell.x : frame.across * frame.down, index);
}

[[kernel]] void effect_drops_met(device uint* const absorbers [[buffer(0)]],
    const device effect_drop* const drops [[buffer(1)]],
    const device uint* const starts [[buffer(2)]],
    const device uint2* const sorted [[buffer(3)]],
    constant effect_drops_frame& frame [[buffer(4)]]) {
    struct Largest {
        float volume;
        uint index;
    };

    const uint index = grid_index().x;
    const effect_drop drop = drops[index];
    const float widest = 0.5F * frame.cell;
    const auto met = [&] {
        const float wide = metal::min(half_width(frame, drop.volume), widest);
        return fold_near(frame, starts, sorted, float2(drop.at), Largest{drop.volume, index}, [&](const uint other, const Largest held) {
            const effect_drop near = drops[other];
            const float reach = touching * (wide + metal::min(half_width(frame, near.volume), widest));
            const bool larger = near.volume > held.volume || (near.volume == held.volume && other < held.index);
            return other != index && larger && metal::distance(float2(near.at), float2(drop.at)) < reach ? Largest{near.volume, other} : held;
        }).index;
    };
    absorbers[index] = drop.volume > 0.0F ? met() : index;
}

[[kernel]] void effect_drops_joined(device effect_drop* const kept [[buffer(0)]],
    const device effect_drop* const drops [[buffer(1)]],
    const device uint* const absorbers [[buffer(2)]],
    const device uint* const starts [[buffer(3)]],
    const device uint2* const sorted [[buffer(4)]],
    constant effect_drops_frame& frame [[buffer(5)]]) {
    const uint place = grid_index().x;
    const uint index = sorted[place].y;
    const effect_drop drop = drops[index];
    const uint absorber = absorbers[index];
    const auto gathered = [&] {
        const float4 own = drop.volume * float4(float2(drop.at), 1.0F, drop.speed);
        const float4 whole = fold_near(frame, starts, sorted, float2(drop.at), own, [&](const uint other, const float4 held) {
            const auto added = [&] {
                const effect_drop near = drops[other];
                return held + near.volume * float4(float2(near.at), 1.0F, near.speed);
            };
            return other != index && absorbers[other] == index ? added() : held;
        });
        return effect_drop{packed_float2(whole.xy / whole.z), drop.moved, whole.z, whole.w / whole.z};
    };
    const auto apart = [&] { return absorbers[absorber] == absorber ? with<&effect_drop::volume>(drop, 0.0F) : drop; };
    kept[place] = drop.volume <= 0.0F ? drop : absorber == index ? gathered() : apart();
}

// --- [PANE]

[[kernel]] void effect_drops_filmed(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> before [[texture(1)]],
    const device effect_drop* const drops [[buffer(0)]],
    const device uint* const starts [[buffer(1)]],
    const device uint2* const sorted [[buffer(2)]],
    constant effect_drops_frame& frame [[buffer(3)]],
    constant effect_drops_stroke* const strokes [[buffer(4)]]) {
    constexpr float micrometers = 1.0e6F;
    constexpr float most_fog = 40.0F;
    const uint2 position = grid_position();
    const float2 point = graphics::shading::sample_position(position) * frame.texel;
    const float2 held = metal::is_null_texture(before) ? float2(0.0F) : before.read(position).rg;
    const float2 aged(metal::max(held.x - frame.dried * micrometers, 0.0F), metal::clamp(held.y + frame.settled, 0.0F, most_fog));
    const float2 swept = fold_near(frame, starts, sorted, point, aged, [&](const uint index, const float2 found) {
        const effect_drop drop = drops[index];
        const float wide = half_width(frame, drop.volume);
        const bool covered = metal::length(segment_offset(point, float2(drop.at) - float2(drop.moved), float2(drop.at))) < wide;
        return covered ? float2(metal::max(found.x, micrometers * film_left(frame, wide, drop.speed)), 0.0F) : found;
    });
    const float2 wiped = fold(Steps<effect_drops_most_strokes>(frame.strokes), swept, [&](const uint index, const float2 found) {
        const constant effect_drops_stroke& stroke = strokes[index];
        const float inside = 0.5F * stroke.width - metal::length(segment_offset(point, float2(stroke.from), float2(stroke.to)));
        const float share = metal::smoothstep(0.0F, 1.0F, inside / metal::max(0.15F * stroke.width, frame.texel));
        return found * (1.0F - share * stroke.wiped) + float2(0.0F, share * stroke.breathed);
    });
    output.write(float4(wiped, 0.0F, 0.0F), position);
}

[[kernel]] void effect_drops_formed(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> film [[texture(1)]],
    const device effect_drop* const drops [[buffer(0)]],
    const device uint* const starts [[buffer(1)]],
    const device uint2* const sorted [[buffer(2)]],
    constant effect_drops_frame& frame [[buffer(3)]]) {
    constexpr float millimeters = 1000.0F;
    constexpr float drawn_out = 2.5F;
    constexpr float necked = 0.15F;
    constexpr float pitch = 0.0012F;
    const uint2 position = grid_position();
    const float2 point = pane_point(frame, position, texture_extent(output));
    const float2 left = sampled_or(film, point / (frame.texel * float2(texture_extent(film))), float4(0.0F)).rg;
    const float seen = 1.0F - metal::smoothstep(0.2F * pitch, 0.5F * pitch, frame.pixel);
    const auto joined = [&](const Dual<2> held, const float wide, const float2 away, const float neck) {
        const Dual<2> inside(1.0F - metal::length_squared(away / wide), -2.0F * away / (wide * wide));
        const auto stood = [&] {
            const Dual<2> height = Cap_shape{frame.slant}(inside)*wide;
            return smooth_maximum(held, height, metal::min3(neck, held.value, height.value));
        };
        return inside.value > 0.0F ? stood() : held;
    };
    const auto beaded = [&] {
        const int2 home = int2(metal::floor(point / pitch));
        const float whole = half_width(frame, 1.0e-6F * left.x * pitch * pitch);
        return fold(Steps<9U>(), Dual<2>(), [&](const uint index, const Dual<2> held) {
            const int2 cell = home + int2(int(index % 3U), int(index / 3U)) - 1;
            const float4 draw = unit_draws(cell, branch(frame.drops.seed, 3U));
            return joined(held, metal::min(whole * metal::mix(0.5F, 1.35F, draw.z * draw.z), 0.5F * pitch), point - (float2(cell) + 0.25F + 0.5F * draw.xy) * pitch, 0.0F);
        });
    };
    const Dual<2> water = fold_near(frame, starts, sorted, point, seen > 0.0F && left.x > 0.0F ? beaded() : Dual<2>(), [&](const uint index, const Dual<2> held) {
        const effect_drop drop = drops[index];
        const float wide = half_width(frame, drop.volume);
        const float2 away = point - float2(drop.at);
        const float2 heading = safe_normalize(float2(drop.moved));
        const float along = metal::dot(away, heading);
        const float longer = 1.0F + (along < 0.0F ? metal::min(drawn_out * drop.speed, 1.0F) : 0.0F);
        return joined(held, wide, away - heading * (along - along / longer), necked * wide);
    });
    output.write(float4(millimeters * water.value, water.slope, left.y + (1.0F - seen) * 0.2F * left.x), position);
}

[[kernel]] void effect_drops_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float> light [[texture(2)]],
    metal::texture2d<float, metal::access::read> form [[texture(3)]],
    constant effect_drops_frame& frame [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::mirrored_repeat, metal::filter::linear, metal::mip_filter::linear);
    constexpr float hidden = 4.0F;
    constexpr float scattered = 0.12F;
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(output);
    const auto drawn = [&] {
        struct Turned {
            float2 shift;
            float passed;
        };

        const float2 at = pane_point(frame, position, extent);
        const float2 size(frame.drops.size);
        const float4 seen(frame.seen);
        const float focal = 0.5F * size.x / metal::tan(0.5F * frame.drops.angle);
        const float2 texels = float2(texture_extent(light));
        const float density = texels.x / (seen.z * size.x);
        const float widest = 0.25F * metal::max(texels.x, texels.y);
        const auto shown = [&](const float2 shift, const float across) { return seen_wide(light, smooth, ((at + shift) / size - seen.xy) / seen.zw, metal::min(across, widest)); };
        const auto turned = [&](const uint2 pixel) {
            const float4 water = form.read(pixel);
            const float3 normal = metal::normalize(float3(-water.yz, 1.0F));
            const float3 leaving = metal::refract(float3(0.0F, 0.0F, 1.0F), -normal, water_index);
            const bool wet = water.x > 0.0F;
            const bool out = leaving.z > 0.0F;
            return Turned{wet && out ? focal * leaving.xy / metal::max(leaving.z, 0.2F) : float2(0.0F), wet ? (out ? 1.0F - dielectric_fresnel(leaving.z, water_index) : 0.0F) : 1.0F};
        };
        const Turned here = turned(position);
        const auto spread = [&] {
            const int2 aside = metal::select(int2(effect_drops_beside), int2(-effect_drops_beside), position + uint(effect_drops_beside) >= extent);
            const float2 right = turned(uint2(metal::max(int2(position) + int2(aside.x, 0), 0))).shift - here.shift + float2(float(aside.x) * frame.pixel, 0.0F);
            const float2 below = turned(uint2(metal::max(int2(position) + int2(0, aside.y), 0))).shift - here.shift + float2(0.0F, float(aside.y) * frame.pixel);
            return shown(here.shift, density * metal::max(metal::length(right), metal::length(below)));
        };
        const float4 water = form.read(position);
        const float4 passed = water.x > 0.0F || metal::is_null_texture(scene) ? spread() : scene.read(position);
        const float4 room = shown(float2(0.0F), widest);
        const float4 through = float4(metal::mix(0.3F * room.rgb, passed.rgb, here.passed), passed.a);
        const float fog = -expm1(-water.w / hidden);
        return fog > 0.0F ? metal::mix(through, metal::mix(shown(float2(0.0F), density * scattered * focal), room, 0.25F), fog) : through;
    };
    output.write(display_encoded(metal::is_null_texture(light) ? float4(0.0F) : drawn(), frame.encoding), position);
}
