#pragma once

#ifdef __METAL_VERSION__
#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/lobes.h"

#include "exposure.h"
#include "fronts.h"
#include "scene.h"
#include "solids.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CAMERA]

struct Camera_sight {
    float2 uv;
    metal::float2x2 steps;
    float covered = 1.0F;
    float met = 1.0F;
};

// --- [PAGE]

enum class Page_part : uint { flap, outside, inside, flat };

struct Page_place {
    float2 source;
    float turn MEANING("Angle the paper has turned through there, half a turn once it lies on its face");
    bool holds;
};

struct Page {
    float2 whole;
    float2 origin;
    float2 peel;
    float first;
    float line;
    float radius;

    static auto of(const effect_transition_page& settings, const Transition_location at) -> Page {
        const float2 whole = at.half_size();
        const float2 origin = (2.0F * settings.corner - 1.0F) * whole;
        const float2 peel = rotation(settings.angle) * (metal::any(origin != 0.0F) ? metal::normalize(-origin) : float2(1.0F, 0.0F));
        const float middle = metal::dot(-origin, peel);
        const float spread = metal::dot(whole, metal::abs(peel));
        return {whole, origin, peel, middle - spread, metal::mix(middle - spread, middle + spread + M_PI_F * settings.radius, at.progress), settings.radius};
    }

    auto reach(const float2 place) const -> float { return metal::dot(place - origin, peel); }

    auto laid(const float along, const float2 place) const -> float2 { return place + peel * (along - reach(place)); }

    auto inset(const float2 source) const -> float { return metal::min(whole.x - metal::abs(source.x), whole.y - metal::abs(source.y)); }

    auto turn(const float3 place) const -> float { return metal::precise::atan2(line - reach(place.xy), radius - place.z); }

    auto over(const float3 place) const -> float2 { return laid(2.0F * line - M_PI_F * radius - reach(place.xy), place.xy); }

    auto rolled(const float3 place) const -> float2 { return laid(line - radius * metal::max(turn(place), 0.0F), place.xy); }

    auto curl(const Eye_ray eye, const float side) const -> float3 {
        const float2 start(reach(eye.point) - line, -radius);
        const float2 rate(metal::dot(eye.rising().xy, peel), 1.0F);
        const float a = metal::length_squared(rate);
        const float b = metal::dot(start, rate);
        return eye.at((side * metal::sqrt(b * b - a * (metal::length_squared(start) - radius * radius)) - b) / a);
    }

    auto met(const Eye_ray eye, const Page_part part) const -> Page_place {
        const auto curled = [&](const float side) {
            const float3 place = curl(eye, side);
            return Page_place{rolled(place), turn(place), present(place.z) && reach(place.xy) <= line && inset(rolled(place)) >= 0.0F};
        };
        switch (part) {
        case Page_part::flap: {
            const float3 top = eye.at(2.0F * radius);
            return {over(top), M_PI_F, reach(top.xy) >= line && inset(over(top)) >= 0.0F};
        }
        case Page_part::outside:
            return curled(1.0F);
        case Page_part::inside:
            return curled(-1.0F);
        case Page_part::flat:
            return {eye.point, 0.0F, reach(eye.point) >= line};
        }
    }

    auto cast(const Lamp lamp, const float2 place, const float ambient, const float footprint) const -> float {
        const float distance = line - reach(place);
        const float height = 2.0F * radius;
        const float2 slide = lamp.slide(height);
        const float slope = metal::dot(slide, peel) / height;
        const float3 crossed(place + slide, height);
        const float flap = metal::min(inset(over(crossed)), reach(crossed.xy) - line);
        const float beside = inset(rolled(float3(laid(line - radius, place), radius)));
        const float roll = metal::min(radius - metal::abs(slope * radius - distance) * metal::rsqrt(1.0F + slope * slope), beside);
        const float direct = metal::max(lamp.shaded(flap, lamp.travel(height), footprint), lamp.shaded(roll, lamp.travel(radius), footprint));
        const float2 edges = distance + float2(metal::max(line - M_PI_F * radius - first, 0.0F), 0.0F);
        const float2 risen = edges * metal::rsqrt(edges * edges + height * height);
        const float around = metal::max(0.5F * (risen.x - risen.y), radius * radius / (distance * distance + radius * radius));
        const float present_roll = ramp(line - first, radius) * metal::smoothstep(0.0F, radius, beside + radius);
        return metal::mix(direct, lamp.depth * present_roll * around, ambient);
    }
};

// --- [CURTAIN]

struct Drape_point {
    float2 place;
    float2 tangent;
};

struct Meander {
    float share;
    float amplitude;
    float4 waves;

    static auto gathered(const float share) -> Meander {
        const float start = 2.0F * metal::sqrt(2.0F * metal::max(1.0F - metal::sqrt(metal::min(share, 1.0F)), 0.0F));
        const float amplitude = fold(Steps<2U>(), start, [&](const uint, const float held) { return held + safe_div(bessel<0U>(held) - share, bessel<1U>(held)); });
        return {share, amplitude, M_1_PI_F * float4(bessel<1U>(amplitude), bessel<2U>(amplitude), bessel<3U>(amplitude), bessel<4U>(amplitude)) / float4(1.0F, 2.0F, 3.0F, 4.0F)};
    }

    auto crest() const -> float { return 2.0F * (waves.x + waves.z); }

    auto operator()(const float along) const -> Drape_point {
        const float2 phase = bearing(math_tau * along);
        const float2 twice(2.0F * phase.x * phase.x - 1.0F, 2.0F * phase.x * phase.y);
        const float across = share * along + waves.y * twice.y + 2.0F * waves.w * twice.x * twice.y;
        return {float2(across, waves.x * (1.0F - phase.x) + waves.z * (1.0F - phase.x * (2.0F * twice.x - 1.0F))), bearing(amplitude * phase.y)};
    }
};

struct Pleat {
    float2 low;
    float2 size;
    Meander curve;

    auto operator()(const float along) const -> Drape_point {
        const Drape_point point = curve(along);
        return {float2(low.y, 0.0F) + point.place * size.x, point.tangent};
    }
};

struct Drape {
    float folds;
    float width_spread;
    float place_spread;
    float share;
    float start;
    uint field;

    static auto of(const effect_transition_curtain& settings, const float opened, const uint field) -> Drape {
        constexpr float widest_width = 0.7F;
        constexpr float widest_place = 0.3F;
        return {
            metal::max(metal::floor(settings.folds / float(settings.leaves)), 1.0F),
            settings.irregularity * widest_width,
            settings.irregularity * widest_place,
            metal::max(1.0F - opened, 1.0F / settings.fullness),
            opened,
            field
        };
    }

    auto bound(const float index) const -> float2 {
        const float inner = float(index > 0.0F && index < folds);
        const float2 draw = inner * float2(width_spread, place_spread) * (unit_draws(int4(int(index), 0, 0, 0), field).xy - 0.5F);
        const float material = (index + draw.x) / folds;
        return float2(material, start + share * (material + (1.0F - share) * draw.y / folds));
    }

    auto pleat(const float index) const -> Pleat {
        const float2 low = bound(index);
        const float2 size = bound(index + 1.0F) - low;
        return {low, size, Meander::gathered(size.y / size.x)};
    }

    auto highest() const -> float { return M_2_PI_F * (1.0F + width_spread) / folds; }

    auto crest() const -> float { return M_2_PI_F * metal::sqrt(1.0F - share) / folds; }

    auto pleats(const float2 beneath) const -> float2 {
        constexpr float overhang = 0.25F * M_1_PI_F;
        const float2 crossed = folds * (beneath.x + beneath.y * float2(0.0F, crest() * (1.0F + width_spread)) - start) / share;
        const float slack = (1.0F - share) * (0.5F * place_spread + overhang * (1.0F + width_spread) / share) + 0.5F * width_spread;
        return metal::floor(float2(metal::max(metal::min(crossed.x, crossed.y) - slack, 0.0F), metal::min(metal::max(crossed.x, crossed.y) + slack, folds - 1.0F)));
    }
};

// --- [GENIE]

struct Funnel_sample {
    float2 point;
    float2 scale;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CAMERA]

template <typename Pictures>
static inline auto sighted(const effect_transition_camera& camera, const Transition_location at, const bool incoming, const Pictures& pictures) -> Camera_sight {
    const float middle = at.excursion();
    const float phase = at.progress - float(incoming);
    const float2 meters = at.meters();
    const float unit = at.side / metal::min(at.extent.x, at.extent.y);
    const float blur = camera.defocus * middle;
    const bool parallax = metal::any(float2(camera.parallax) != 0.0F) || (blur > 0.0F && pictures.has_depth(incoming));
    const float2 opening = pupil(camera, at) / meters;
    const float pitch = metal::max(camera.mosaic * effect_transition_stepped(middle, camera.mosaic_steps) / unit, 0.0F);
    const float2 pixel = at.uv * at.extent;
    const auto tiled = [&] { return metal::select(at.uv, (metal::floor(pixel / pitch) + 0.5F) * pitch / at.extent, at.pixel < pitch); };
    const float2 place = pitch > metal::min(at.pixel.x, at.pixel.y) ? tiled() : at.uv;
    const float2 width = metal::max(at.pixel, metal::max(pitch, blur / unit * at.spread * metal::sqrt(M_PI_F)));
    const float scale = metal::exp2(-camera.zoom * phase);
    const metal::float2x2 turned = scale * rotation(-camera.roll * phase);
    const float2 center(camera.center);
    const float2 arm = turned * ((place - center) * at.extent) / at.extent + center + float2(camera.travel) * phase + (parallax ? float2(0.0F) : opening);
    const bool mirrored = camera.border == effect_transition_border_mirrored;
    const float2 shown = mirrored ? 1.0F - metal::abs(2.0F * metal::fract(0.5F * arm) - 1.0F) : metal::saturate(arm);
    const metal::float2x2 steps(turned[0] * width.x / at.extent, turned[1] * width.y / at.extent);
    const float covered = framed(mirrored ? at.uv : arm, at.extent / at.pixel / (mirrored ? 1.0F : scale));
    const auto marched = [&] {
        constexpr uint most = effect_transition_limit_steps;
        const uint depths = metal::clamp(camera.steps, 1U, most);
        const float step = 1.0F / float(depths);
        const auto displaced = [&](const float depth) { return shown + float2(camera.parallax) / meters * phase * (1.0F - depth) - opening * (depth + camera.focus / at.side); };
        const auto visited = [&](const uint index, const float4 held) {
            const float depth = metal::min(1.0F, float(index) * step);
            const float2 reached = displaced(depth);
            const float stored = metal::all(reached == metal::saturate(reached)) ? pictures.depth(reached, incoming) : -1.0F;
            const bool valid = stored >= 0.0F && stored <= 1.0F;
            const float gap = valid ? stored - depth : 0.0F;
            const bool hit = valid && gap <= 0.0F && gap >= -2.0F * step;
            const float back = held.w > 0.0F && hit ? step * gap / (held.w - gap) : 0.0F;
            return hit ? float4(displaced(depth + back), 1.0F, gap) : float4(shown, 0.0F, gap);
        };
        return fold(Steps<most + 1U>(depths + 1U), float4(shown, 0.0F, 0.0F), visited, [](const float4 held) { return held.z == 0.0F; });
    };
    const float4 found = parallax ? marched() : float4(shown, 1.0F, 0.0F);
    return {found.xy, steps, covered, found.z};
}

template <typename Pictures>
static inline auto pictured(const effect_transition_scene& scene, const Transition_location& at, const Camera_sight first, const Camera_sight second, const Pictures& pictures) -> float4 {
    const auto passage = Front_passage<Pictures>::of(scene, at, first.uv, first.steps, pictures);
    const float share = passage.opening.changed;
    const auto held = [&] {
        const float4 color = passage.first(first.uv, first.steps);
        return passage.raised() ? lit(scene, color, passage.normal({}), float3(0.0F, 0.0F, 1.0F), 1.0F, 1.0F) : color;
    };
    const effect_transition_dissolve& dissolve = scene.camera.dissolve;
    const float kept = 1.0F - faded(dissolve.leaving, at.progress, 0.0F);
    const float2 shares((1.0F - share) * kept, 1.0F - (1.0F - share) * (1.0F - faded(dissolve.arriving, at.progress, 0.0F)));
    const float2 covered = float2(first.covered, second.covered) * (first.met == second.met ? float2(1.0F) : float2(first.met, second.met));
    const float2 lasting = shares * passage.way.trusted * covered;
    const float2 weights = metal::any(lasting > 0.0F) ? lasting : covered;
    const float total = weights.x + weights.y;
    const float gain = shares.x + shares.y;
    const float filled = metal::saturate(covered.x + covered.y);
    const auto combined = [&] {
        const float part = weights.y / total;
        const float surface = kept * covered.x * passage.way.trusted.x;
        const bool emitting = surface * passage.opening.light > 0.0F && metal::any(scene.fronts[passage.last].emission != 0.0F);
        const float4 left = part < 1.0F || emitting ? held() : float4(0.0F);
        const float4 right = part > 0.0F ? passage.second(second.uv, second.steps) : float4(0.0F);
        const float4 light = left * (1.0F - part) + right * part;
        const auto developed = [&] {
            const float share_right = safe_div(part * right.a, light.a);
            const auto density = [](const float4 value) { return metal::log2(metal::max(unpremultiply(value).rgb, FLT_MIN)); };
            const float3 exposed = metal::exp2(metal::mix(density(left), density(right), share_right)) * light.a;
            return float4(metal::mix(light.rgb, exposed, dissolve.density), light.a);
        };
        const float4 mixed = dissolve.density > 0.0F && part > 0.0F && part < 1.0F ? developed() : light;
        return passage.marked(mixed * (filled * gain), surface * left.a, part * (1.0F - right.a));
    };
    const float4 image = (total > 0.0F ? combined() : float4(0.0F)) + (1.0F - filled * metal::min(gain, 1.0F)) * scene.frame.surround;
    const float middle = at.excursion();
    const float veiled = scene.camera.veil.a * middle;
    return float4((image.rgb * (1.0F - veiled) + scene.camera.veil.rgb * (veiled * image.a)) * metal::exp2(scene.camera.exposure * middle), image.a);
}

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_scene&, const Transition_location at, const Pictures pictures) -> float4 {
    return pictured(scene, at, sighted(scene.camera, at, false, pictures), sighted(scene.camera, at, true, pictures), pictures);
}

// --- [PAGE]

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_page& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const effect_transition_light& light = scene.light;
    const Page page = Page::of(settings, at);
    const Eye_ray sight = Eye_ray::through(scene, at, 2.0F * settings.radius);
    const auto shade = [&](const float standing) { return standing * page.cast(Lamp::leaving(scene, at.progress), sight.point, light.ambient, at.step().y); };
    const auto laid = [&](const uint index, const Sheet_layer held) {
        const auto part = Page_part(index);
        const Page_place here = page.met(sight, part);
        const auto seen = [&]() -> Sheet_view {
            const float2 lean = bearing(here.turn);
            const float3 front(page.peel * lean.y, lean.x);
            const bool reverse = part < Page_part::inside;
            return {
                .normal = reverse ? -front : front,
                .ways = Sheet_view::ways_along(page.peel, float3(page.peel * lean.x, -lean.y)),
                .toward = sight.toward(),
                .reverse = reverse,
                .sky = part == Page_part::inside ? 1.0F - 0.5F * light.shadow : 1.0F,
                .shade = part == Page_part::flat ? shade(held.left) : 0.0F
            };
        };
        const auto source = [&](const Eye_ray eye) {
            const float2 near = page.met(eye, part).source;
            return present(near.x) ? near : here.source;
        };
        const auto shown = [&] { return printed(at, sight, source, [&](const float2 uv, const metal::float2x2 steps) { return sheet_layer(scene, at, uv, steps, seen(), pictures); }); };
        return here.holds ? held.over(shown()) : held;
    };
    const Sheet_layer sheet = fold(Steps<4U>(), Sheet_layer{}, laid, [](const Sheet_layer held) { return held.open(); });
    return sheet.before([&] { return second_behind(scene, at, sight, 0.0F, sheet, shade(sheet.left), pictures); });
}

// --- [CURTAIN]

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_curtain& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const effect_transition_light& light = scene.light;
    constexpr uint most_pleats = 16U;
    constexpr uint samples = 12U;
    const float2 drawn = bearing(settings.angle);
    const float2 hanging = float2(-drawn.y, drawn.x) * metal::copysign(1.0F, drawn.x);
    const float2 seen = at.point() + at.jitter * at.step() - pupil(scene.camera, at) * (scene.camera.focus / at.side);
    const float2 half_size = extent_along(drawn, at.half_size());
    const bool parted = settings.leaves > 1U;
    const float sense = parted && metal::dot(seen, drawn) < 0.0F ? -1.0F : 1.0F;
    const float2 heading = sense * drawn;
    const float size = parted ? half_size.x : 2.0F * half_size.x;
    const float origin = parted ? 0.0F : -half_size.x;
    const float down = metal::saturate(0.5F + 0.5F * metal::dot(seen, hanging) / half_size.y);
    const float opened = at.progress * (1.0F - metal::min(4.0F * settings.sway / size, 1.0F) * down * down * (1.0F - at.progress));
    const Drape drape = Drape::of(settings, opened, branch(scene.frame.seed, sense < 0.0F ? 1U : 0U));
    const Eye_ray sight = Eye_ray::through(scene, at, drape.highest() * size);
    const float2 beneath((metal::dot(seen, heading) - origin) / size, metal::dot(sight.rising().xy, heading));
    const auto rate = [&](const Drape_point point) { return point.tangent.x - beneath.y * point.tangent.y; };
    const float2 ends = drape.pleats(beneath);
    const float3 found = fold(Steps<most_pleats>(ends.y - ends.x + 1.0F), float3(-1.0F), [&](const uint offset, const float3 highest) {
        const float index = ends.x + float(offset);
        const Pleat pleat = drape.pleat(index);
        const auto gap = [&](const Drape_point point) { return (point.place.x - beneath.x - beneath.y * point.place.y) / pleat.size.x; };
        return fold(Steps<samples>(), float4(highest, gap(pleat(0.0F))), [&](const uint sample, const float4 held) {
            const float2 span = float2(uint2(sample, sample + 1U)) / float(samples);
            const float after = gap(pleat(span.y));
            const auto crossed = [&] {
                const float root = fold(Steps<3U>(), metal::mix(span.x, span.y, held.w / (held.w - after)), [&](const uint, const float along) {
                    const Drape_point point = pleat(along);
                    return metal::clamp(along - safe_div(gap(point), rate(point)), span.x, span.y);
                });
                const float height = pleat(root).place.y;
                return height > held.x ? float3(height, root, index) : held.xyz;
            };
            return float4(held.w * after <= 0.0F && held.w != after ? crossed() : held.xyz, after);
        }).xyz;
    });
    const auto hung = [&]() -> Sheet_layer {
        constexpr float edge_on = 0.05F;
        const Pleat pleat = drape.pleat(found.z);
        const Drape_point point = pleat(found.y);
        const float turned = metal::copysign(metal::max(metal::abs(rate(point)), edge_on), rate(point));
        const auto step = [&](const float2 offset) { return (heading * (metal::dot(offset, heading) / turned) + hanging * metal::dot(offset, hanging)) * at.pixel / at.extent; };
        const metal::float2x2 steps(step(float2(1.0F, 0.0F)), step(float2(0.0F, 1.0F)));
        const float2 source = heading * (origin + (pleat.low.x + found.y * pleat.size.x) * size) + hanging * metal::dot(sight.at(point.place.y * size).xy, hanging);
        const float3 front(-point.tangent.y * heading, point.tangent.x);
        const float groove = 0.5F * pleat.size.y;
        const float sky = groove / metal::length(float2(groove, metal::max(pleat.curve.crest() * pleat.size.x - point.place.y, 0.0F)));
        const Sheet_view view{
            .normal = front.z < 0.0F ? -front : front,
            .ways = Sheet_view::ways_along(heading, float3(heading * point.tangent.x, point.tangent.y)),
            .toward = sight.toward(),
            .reverse = front.z < 0.0F,
            .sky = metal::mix(1.0F, sky, light.shadow)
        };
        return sheet_layer(scene, at, at.frame_uv(source) - steps * at.jitter, steps, view, pictures);
    };
    const Sheet_layer sheet = found.x >= 0.0F ? hung() : Sheet_layer{};
    return sheet.before([&] {
        const Lamp lamp = Lamp::leaving(scene, at.progress);
        const float height = 0.5F * drape.crest() * size;
        const float along = (metal::dot(seen + lamp.slide(height), heading) - origin) / size - drape.start;
        const float shade = lamp.shaded(metal::min(along, drape.share - along) * size, lamp.travel(height), at.step().y + 0.5F * height);
        return second_behind(scene, at, sight, 0.0F, sheet, sheet.left * shade, pictures);
    });
}

// --- [MELT]

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_melt& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const effect_transition_light& light = scene.light;
    const float thickness = scene.stock.thickness;
    const float runs = 1.0F / metal::max(settings.run, at.step().y);
    constexpr float contrast = 6.0F;
    constexpr float2 second_run(2.0F, 0.35F);
    const float2 whole = 2.0F * at.half_size();
    const float2 point = at.point() + 0.5F * whole + at.jitter * at.step();
    const float bead = metal::max(thickness, at.step().y);
    const float total = (whole.y + bead) / (1.0F - settings.stretch) * at.progress * at.progress;
    const auto level = [&](const float frequency, const uint stream) { return perlin_noise<float4>(float2(point.x * frequency, 0.5F), branch(scene.frame.seed, stream)).xw * float2(frequency, 1.0F); };
    const float2 noise = level(runs, 0U) + second_run.y * level(second_run.x * runs, 1U);
    const float share = 1.0F / (1.0F + metal::exp(-contrast * noise.y));
    const float fallen = total * (1.0F + settings.unevenness * share);
    const float lean = total * settings.unevenness * contrast * share * (1.0F - share) * noise.x * (1.0F - settings.stretch);
    const float thinning = 1.0F + fallen * settings.stretch / whole.y;
    const float under = point.y - fallen * (1.0F - settings.stretch);
    const float below = under * metal::rsqrt(1.0F + lean * lean);
    const float formed = metal::saturate(fallen / bead);
    const auto film = [&]() -> Sheet_layer {
        const float curve = formed * metal::saturate(1.0F - below / bead);
        const float2 inward = metal::normalize(float2(-lean, 1.0F));
        const float swelling = metal::clamp(thickness * runs * lean / metal::max(fallen, bead), -1.0F, 1.0F);
        const float3 normal = metal::normalize(float3(-inward * curve - float2(swelling, 0.0F), metal::sqrt(1.0F - curve * curve) + FLT_EPSILON));
        const metal::float2x2 steps(float2(1.0F, -lean / thinning) * at.pixel.x / at.extent, float2(0.0F, at.pixel.y / (thinning * at.extent.y)));
        return sheet_layer(scene, at, float2(point.x, under / thinning) / whole - steps * at.jitter, steps, {.normal = normal}, pictures);
    };
    const auto strips = [&] {
        const float count = metal::ceil(whole.x * runs);
        const float width = whole.x / count;
        const float pixel = at.step().y;
        const float fiber = metal::max(scene.stock.fiber, pixel);
        const float stray = metal::min(scene.stock.raggedness, 0.5F * width);
        const auto edge = [&](const int number, const float y) {
            const float along = float(number) * width;
            const uint key = branch(scene.frame.seed, uint(number));
            const auto rough = [&] {
                const float detail = metal::max(metal::log2(width / fiber), 0.0F);
                const float offset = fbm(float2(y / width, 0.5F), {.detail = detail, .roughness = 0.5F, .lacunarity = 2.0F}, key, pixel / width);
                return metal::clamp(offset, -1.0F, 1.0F) * stray;
            };
            return number <= 0 ? 0.0F : float(number) >= count ? whole.x : along + rough();
        };
        const auto torn = [&](const uint index, const Sheet_layer held) {
            const int number = int(metal::floor(point.x / width)) + int(index) - 1;
            const float distance = total * (1.0F + settings.unevenness * unit_draws(uint(number), scene.frame.seed).x);
            const float scale = 1.0F + distance * settings.stretch / whole.y;
            const float y = (point.y - distance * (1.0F - settings.stretch)) / scale;
            const float right = edge(number + 1, y) - point.x;
            const float gap = metal::min(point.x - edge(number, y), right);
            const auto strip = [&] {
                const float white = metal::saturate(1.0F - gap / fiber) * scene.stock.edge.a * metal::saturate(distance / fiber);
                const Sheet_view view{.coat = float4(scene.stock.edge.rgb * white, white)};
                const metal::float2x2 steps(at.steps()[0], at.steps()[1] / scale);
                return held.over(sheet_layer(scene, at, float2(point.x, y) / whole - steps * at.jitter, steps, view, pictures));
            };
            return gap >= 0.0F && y >= 0.0F && y <= whole.y && right > 0.0F ? strip() : held;
        };
        return fold(Steps<3U>(), Sheet_layer{}, torn);
    };
    const Sheet_layer sheet = settings.torn != 0U ? strips() : below >= 0.0F ? film() : Sheet_layer{};
    return sheet.before([&] {
        const Lamp lamp = Lamp::leaving(scene, at.progress);
        const float contact = safe_div(thickness * thickness, below * below + thickness * thickness);
        const float cast = lamp.shaded(lamp.slide(thickness).y + below, lamp.travel(thickness), at.step().y);
        return bared(scene, at, pictures.second(at.uv + sheet.beyond), settings.torn != 0U ? 0.0F : sheet.left * metal::max(0.5F * lamp.depth * light.ambient * contact, cast));
    });
}

// --- [GENIE]

static inline auto funneled(const effect_transition_genie& genie, const float2 uv, const float progress) -> Funnel_sample {
    const bool sideways = genie.edge == effect_transition_edge_left || genie.edge == effect_transition_edge_right;
    const bool mirrored = genie.edge == effect_transition_edge_top || genie.edge == effect_transition_edge_left;
    const auto turned = [&](const float2 place) { return metal::select(place, place.yx, sideways); };
    const auto flipped = [&](const float2 place) { return float2(place.x, mirrored ? 1.0F - place.y : place.y); };
    const auto passed = [&](const float2 range) { return range.x < range.y ? metal::smoothstep(range.x, range.y, progress) : metal::step(range.x, progress); };
    const float4 into(genie.into);
    const float2 low = flipped(turned(into.xy));
    const float2 high = flipped(turned(into.xy + into.zw));
    const float2 phases(passed(genie.near), passed(genie.far));
    const float edge = metal::max(low.y, high.y);
    const float2 ends = metal::mix(float2(0.0F, 1.0F), float2(metal::mix(edge, metal::min(low.y, high.y), genie.kept), edge), phases.yx);
    const float2 point = flipped(turned(uv));
    const float height = metal::max(ends.y - ends.x, 1e-4F);
    const float along = (point.y - ends.x) / height;
    const float share = metal::mix(phases.x * (0.5F - 0.5F * metal::cospi(metal::saturate(along))), 1.0F, genie.kept * phases.y);
    const float center = metal::mix(0.5F, 0.5F * (low.x + high.x), share);
    const float width = metal::max(metal::mix(1.0F, high.x - low.x, share), 1e-3F);
    return {turned(flipped(float2(0.5F + (point.x - center) / width, along))), turned(float2(width, height))};
}

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_genie& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const Funnel_sample source = funneled(settings, at.uv, at.progress);
    const auto beside = [&](const float2 pixels) { return funneled(settings, at.beside(pixels).uv, at.progress).point - source.point; };
    const float held = framed(source.point, source.scale * at.extent / at.pixel);
    const metal::float2x2 steps(beside(float2(1.0F, 0.0F)), beside(float2(0.0F, 1.0F)));
    const Sheet_layer sheet = held > 0.0F ? sheet_layer(scene, at, metal::saturate(source.point), steps, {.opacity = held}, pictures) : Sheet_layer{};
    return sheet.before([&] { return bared(scene, at, pictures.second(at.uv + sheet.beyond), 0.0F); });
}

// --- [CONTAINER]

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_container& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const float4 rectangle = metal::mix(settings.from_rect, settings.to_rect, at.progress);
    const float2 meters = at.meters();
    const float2 extent = metal::max(rectangle.zw * meters, at.step());
    const float2 local = at.from(rectangle.xy);
    const float2 offset = local - 0.5F * extent;
    const auto outline = [&] {
        const float2 point = local / extent;
        const float2 distances = pictures.guided(metal::saturate(point), true).xy;
        const float away = metal::length((point - metal::saturate(point)) * extent);
        return metal::mix(distances.x, distances.y, at.progress) * metal::min(extent.x, extent.y) + away;
    };
    const auto rounded = [&] { return Rounded_rectangle{0.5F * extent, float4(metal::mix(settings.from_radius, settings.to_radius, at.progress)), 1.0F}(offset.x, offset.y).distance; };
    const float distance = settings.drawn != 0U ? outline() : rounded();
    const float filled = shape_coverage(distance, at.step().x);
    const float4 shade = premultiply(settings.shadow, settings.shadow_feather > 0.0F ? blurred_coverage(distance / at.step().x, settings.shadow_feather / at.step().x) : 0.0F);
    const float2 widths = extent / meters;
    const float narrowed = 1.0F / metal::max(widths.x, widths.y);
    const auto shown = [&] {
        const Camera_sight sight{0.5F + (metal::saturate(local / extent) - 0.5F) * widths * narrowed, at.steps() * narrowed};
        const float4 picture = pictured(scene, at, sight, sight, pictures);
        return source_over(shade * picture.a, picture * filled);
    };
    return filled > 0.0F || shade.a > 0.0F ? shown() : float4(0.0F);
}

#endif
