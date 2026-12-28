#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "fronts.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/lobes.h"
#include "scene.h"
#include "solids.h"

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [PANELS]

struct Panel {
    float3 origin;
    float3 along;
    float3 normal;
    float3 size;
    float2 heading;
    float home;
    float sense;

    auto across() const -> float2 { return float2(-heading.y, heading.x); }

    auto bounds() const -> Solid_bounds { return {origin + 0.5F * (size.x * along - size.z * normal), metal::length(float3(0.5F * size.x, size.y, 0.5F * size.z))}; }

    auto breadth(const float3 direction) const -> float { return size.z + metal::abs(metal::dot(normal, direction)) * size.x; }

    auto cut(const Ray ray) const -> Solid_hit {
        const Ray local{ray.origin - origin, ray.direction};
        return Solid_hit{}
            .between(local, normal, float2(0.0F, size.z), uint2(0U, 1U))
            .between(local, along, float2(size.x, 0.0F), uint2(1U))
            .between(local, float3(across(), 0.0F), float2(size.y), uint2(1U));
    }

    auto source(const float3 point, const uint) const -> float2 {
        const float3 offset = point - origin;
        return heading * (home + sense * metal::dot(offset, along)) + across() * metal::dot(offset.xy, across());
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

struct Funnel_section {
    float center;
    float width;
};

struct Funnel_sample {
    float2 point;
    float2 scale;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PAGE]

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_page& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const effect_transition_light& light = scene.light;
    const Page page = Page::of(settings, at);
    const Eye_ray sight = Eye_ray::through(scene, at, 2.0F * settings.radius);
    const auto shade = [&](const float standing) { return standing * page.cast(Lamp::leaving(light, at.progress), sight.point, light.ambient, at.step().y); };
    const auto laid = [&](const uint index, const Sheet_layer held) {
        const auto part = Page_part(index);
        const Page_place here = page.met(sight, part);
        const auto seen = [&]() -> Sheet_view {
            const float2 lean = bearing(here.turn);
            const float3 front(page.peel * lean.y, lean.x);
            const bool reverse = part < Page_part::inside;
            return {
                .normal = reverse ? -front : front,
                .ways = sheet_ways(page.peel, float3(page.peel * lean.x, -lean.y), float3(-page.peel.y, page.peel.x, 0.0F)),
                .toward = sight.toward(),
                .reverse = reverse,
                .opacity = 1.0F - left(scene.camera.dissolve, at.progress),
                .sky = part == Page_part::inside ? 1.0F - 0.5F * light.shadow : 1.0F,
                .shade = part == Page_part::flat ? shade(held.left) : 0.0F
            };
        };
        const auto source = [&](const Eye_ray eye) {
            const float2 near = page.met(eye, part).source;
            return present(near.x) ? near : here.source;
        };
        const auto shown = [&] { return printed(at, sight.perspective, source, [&](const float2 uv, const metal::float2x2 steps) { return sheet_layer(scene, at, uv, steps, seen(), pictures); }); };
        return here.holds ? held.over(shown()) : held;
    };
    const Sheet_layer sheet = fold(Steps<4U>(), Sheet_layer{}, laid, [](const Sheet_layer held) { return held.open(); });
    return sheet.before([&] { return second_behind(scene, at, sight.perspective, 0.0F, sheet, shade(sheet.left), pictures); });
}

// --- [PANELS]

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_panels& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const effect_transition_light& light = scene.light;
    const float3 heading(bearing(settings.angle), 0.0F);
    const float2 whole = extent_along(heading.xy, at.half_size());
    const Lamp lamp = Lamp::leaving(light, at.progress);
    const bool swinging = settings.swing > 0.0F;
    const float leaves = metal::clamp(metal::floor(settings.count), 1.0F, swinging ? 2.0F : float(effect_transition_limit_folds));
    const float3 size(2.0F * whole.x / leaves, whole.y, metal::max(scene.stock.thickness, at.step().y));
    const float2 bend = bearing(at.progress * metal::max(settings.swing, 0.5F * M_PI_F));
    const float deepest = swinging ? 0.0F : size.x * bend.y;
    const float stacked = whole.x + leaves * size.z * at.progress;
    const auto hinged = [&](const uint index) -> Panel {
        const float side = index == 0U && leaves > 1.0F ? -1.0F : 1.0F;
        const float3 outward = side * heading;
        return {outward * (whole.x + size.z * at.progress), float3(-outward.xy * bend.x, bend.y), float3(outward.xy * bend.y, bend.x), size, heading.xy, side * whole.x, -side};
    };
    const auto folded = [&](const uint index) -> Panel {
        const float rise = 2.0F * float(index & 1U) - 1.0F;
        const float start = stacked - (leaves - float(index)) * size.x * bend.x;
        return {
            float3(heading.xy * start, -0.5F * (1.0F + rise) * deepest),
            float3(heading.xy * bend.x, rise * bend.y),
            float3(-rise * heading.xy * bend.y, bend.x),
            size,
            heading.xy,
            float(index) * size.x - whole.x,
            1.0F
        };
    };
    const auto among = [&](const Ray ray, const float2 heights, const float widening) {
        const float2 places(metal::dot(place_at(ray, heights.x), heading.xy), metal::dot(place_at(ray, heights.y), heading.xy));
        const float2 reached = float2(metal::min(places.x, places.y), metal::max(places.x, places.y)) + float2(-1.0F, 1.0F) * (size.z + widening);
        const float2 ends = swinging ? float2(0.0F, leaves - 1.0F) : metal::clamp(metal::floor(leaves - (stacked - reached) / metal::max(size.x * bend.x, FLT_EPSILON)), 0.0F, leaves - 1.0F);
        return [&, ends](const auto initial, const auto step) {
            return fold(Steps<effect_transition_limit_folds>(ends.y - ends.x + 1.0F), initial, [&](const uint offset, const auto held) {
                const uint index = uint(ends.x) + offset;
                return step(swinging ? hinged(index) : folded(index), held);
            });
        };
    };
    const auto occluded = [&](const float3 point, const float3 normal) {
        const float3 start = point + normal * at.step().y;
        return shaded(among({start, lamp.direction}, float2(metal::min(start.z, 0.0F), 0.0F), lamp.travel(metal::max(-start.z, 0.0F)) * lamp.radius + at.step().y), lamp, start, at.step().y);
    };
    const Eye_ray sight = Eye_ray::through(scene, at, swinging ? size.x : 0.0F);
    const Ray falling = sight.falling(1.0F + size.x);
    const Traced<Panel> found = nearest<Panel>(among(falling, float2(-deepest - size.z, 0.0F), at.step().y), falling);
    const auto shown = [&] {
        const float valley = swinging ? 0.0F : metal::saturate(-found.point.z / size.x);
        const Sheet_view seen{
            .normal = found.hit.normal,
            .ways = sheet_ways(heading.xy, found.solid.sense * found.solid.along, float3(found.solid.across(), 0.0F)),
            .toward = sight.toward(),
            .reverse = found.hit.face != 0U,
            .opacity = 1.0F - left(scene.camera.dissolve, at.progress),
            .sun = 1.0F - occluded(found.point, found.hit.normal),
            .sky = 1.0F - light.shadow * valley
        };
        return printed(at, sight.perspective, found, [&](const float2 uv, const metal::float2x2 steps) { return sheet_layer(scene, at, uv, steps, seen, pictures); });
    };
    const Sheet_layer sheet = found.hit.met() ? shown() : Sheet_layer{};
    return sheet.before([&] {
        const float depth = settings.recede * (1.0F - at.progress) * (1.0F - at.progress);
        const float2 place = sight.at(-depth).xy;
        const float shade = sheet.left * occluded(float3(place, -metal::max(depth, deepest)), float3(0.0F, 0.0F, 1.0F));
        return metal::all(metal::abs(place) <= at.half_size()) ? second_behind(scene, at, sight.perspective, -depth, sheet, shade, pictures) : bared(scene, at, scene.frame.surround, shade);
    });
}

// --- [CURTAIN]

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_curtain& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const effect_transition_light& light = scene.light;
    constexpr uint most_pleats = 16U;
    constexpr uint samples = 12U;
    const float2 drawn = bearing(settings.angle);
    const float2 hanging = float2(-drawn.y, drawn.x) * metal::copysign(1.0F, drawn.x);
    const float2 seen = at.point() + at.jitter * at.step();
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
            .ways = sheet_ways(heading, float3(heading * point.tangent.x, point.tangent.y), float3(-heading.y, heading.x, 0.0F)),
            .toward = sight.toward(),
            .reverse = front.z < 0.0F,
            .opacity = 1.0F - left(scene.camera.dissolve, at.progress),
            .sky = metal::mix(1.0F, sky, light.shadow)
        };
        return sheet_layer(scene, at, at.frame_uv(source) - steps * at.jitter, steps, view, pictures);
    };
    const Sheet_layer sheet = found.x >= 0.0F ? hung() : Sheet_layer{};
    return sheet.before([&] {
        const Lamp lamp = Lamp::leaving(light, at.progress);
        const float height = 0.5F * drape.crest() * size;
        const float along = (metal::dot(seen + lamp.slide(height), heading) - origin) / size - drape.start;
        const float shade = lamp.shaded(metal::min(along, drape.share - along) * size, lamp.travel(height), at.step().y + 0.5F * height);
        return second_behind(scene, at, sight.perspective, 0.0F, sheet, sheet.left * shade, pictures);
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
        return sheet_layer(scene, at, float2(point.x, under / thinning) / whole - steps * at.jitter, steps, {.normal = normal, .opacity = 1.0F - left(scene.camera.dissolve, at.progress)}, pictures);
    };
    const Sheet_layer sheet = below >= 0.0F ? film() : Sheet_layer{};
    return sheet.before([&] {
        const Lamp lamp = Lamp::leaving(light, at.progress);
        const float contact = safe_div(thickness * thickness, below * below + thickness * thickness);
        const float cast = lamp.shaded(lamp.slide(thickness).y + below, lamp.travel(thickness), at.step().y);
        return bared(scene, at, pictures.second(at.uv + sheet.beyond), sheet.left * metal::max(0.5F * lamp.depth * light.ambient * contact, cast));
    });
}

// --- [GENIE]

template <typename Profile>
static inline auto funnel_source(const float2 point, const float2 ends, const float source_center, const Profile profile) -> Funnel_sample {
    const float height = metal::max(ends.y - ends.x, 1e-4F);
    const float along = (point.y - ends.x) / height;
    const Funnel_section section = profile(along);
    const float width = metal::max(section.width, 1e-3F);
    return {float2(source_center + (point.x - section.center) / width, along), float2(width, height)};
}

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
    const Funnel_sample source = funnel_source(flipped(turned(uv)), ends, 0.5F, [&](const float along) -> Funnel_section {
        const float share = metal::mix(phases.x * (0.5F - 0.5F * metal::cospi(metal::saturate(along))), 1.0F, genie.kept * phases.y);
        return {metal::mix(0.5F, 0.5F * (low.x + high.x), share), metal::mix(1.0F, high.x - low.x, share)};
    });
    return {turned(flipped(source.point)), turned(source.scale)};
}

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_genie& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const Funnel_sample source = funneled(settings, at.uv, at.progress);
    const auto beside = [&](const float2 pixels) { return funneled(settings, at.beside(pixels).uv, at.progress).point - source.point; };
    const float held = framed(source.point, source.scale * at.extent / at.pixel) * (1.0F - left(scene.camera.dissolve, at.progress));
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
    const float distance = Rounded_rectangle{0.5F * extent, float4(metal::mix(settings.from_radius, settings.to_radius, at.progress)), 1.0F}(offset.x, offset.y).distance;
    const float filled = shape_coverage(distance, at.step().x);
    const float4 shade = premultiply(settings.shadow, settings.shadow_feather > 0.0F ? blurred_coverage(distance / at.step().x, settings.shadow_feather / at.step().x) : 0.0F);
    const float2 widths = extent / meters;
    const float2 uv = 0.5F + (metal::saturate(local / extent) - 0.5F) * widths / metal::max(widths.x, widths.y);
    const auto shown = [&] {
        const float4 picture = crossed(scene, at, uv, uv, at.steps() * (1.0F / metal::max(widths.x, widths.y)), arrived(scene.camera.dissolve, at.progress, at.progress), pictures);
        return source_over(shade * picture.a, picture * filled);
    };
    return filled > 0.0F || shade.a > 0.0F ? shown() : float4(0.0F);
}

// --- [MORPH]

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_morph& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const auto followed = [&](const bool incoming) {
        const float phase = incoming ? 1.0F - at.progress : at.progress;
        const float3 travel = pictures.motion(at.uv, incoming, phase);
        const float2 site = at.uv - phase * travel.xy;
        const float2 paired = site + travel.xy;
        const auto accepted = [&] {
            const float3 back = pictures.motion(paired, !incoming);
            const float agree = 1.0F - metal::smoothstep(settings.consistency, 2.0F * settings.consistency, metal::length(travel.xy + back.xy));
            const float held = 1.0F - metal::smoothstep(0.5F * settings.longest, settings.longest, metal::max(metal::length(travel.xy), metal::length(back.xy)));
            return travel.z * back.z * agree * held * clearance(at.uv, metal::max(metal::abs(travel.xy), metal::abs(back.xy)));
        };
        const bool inside = metal::all(site == metal::saturate(site)) && metal::all(paired == metal::saturate(paired));
        return float3(site, inside && travel.z > 0.0F ? accepted() : 0.0F);
    };
    const auto changed = [&](const float2 first, const float2 second, const float share) { return crossed(scene, at, first, second, at.steps(), share, pictures); };
    const auto plain = [&] { return changed(at.uv, at.uv, arrived(scene.camera.dissolve, at.progress, at.progress)); };
    const auto guided = [&] {
        const float3 start = followed(false);
        const float3 end = followed(true);
        const float2 weights = float2(1.0F - at.progress, at.progress) * float2(start.z, end.z);
        const float mass = weights.x + weights.y;
        const auto resolved = [&] { return shading::mixed(settings.strength * metal::max(start.z, end.z), plain, [&] { return changed(start.xy, end.xy, weights.y / mass); }); };
        return mass > 0.0F ? resolved() : plain();
    };
    return settings.strength > 0.0F ? guided() : plain();
}

#endif
