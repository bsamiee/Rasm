#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "fronts.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/primitives.h"
#include "scene.h"
#include "solids.h"
#include "wipe.h"

// --- [TYPES] ---------------------------------------------------------------------------

template <uint Columns_per_boundary>
struct Cell_path {
    float2 start;
    float2 finish;
    float2 count;
    float overhang;

    template <typename Held, typename Step, typename Continue>
    auto operator()(const Held initial, const Step step, const Continue continuing) const -> Held {
        constexpr uint side = effect_transition_limit_prisms;
        constexpr uint most = side + Columns_per_boundary * (side - 1U);
        const float2 travel = finish - start;
        const float2 sense = metal::copysign(float2(1.0F), travel);
        const float2 rows = metal::clamp(metal::floor(float2(start.y, finish.y)), 0.0F, count.y - 1.0F);
        const float2 across = float2(metal::min(start.x, finish.x) - overhang, metal::max(start.x, finish.x) + overhang);
        const float2 columns = metal::clamp(metal::floor(across), 0.0F, count.x - 1.0F);
        const bool inside = across.y >= 0.0F && across.x <= count.x && metal::max(start.y, finish.y) >= 0.0F && metal::min(start.y, finish.y) <= count.y;
        const float visits = columns.y - columns.x + 1.0F + (1.0F + metal::ceil(2.0F * overhang)) * metal::abs(rows.y - rows.x);
        const float2 boundary = metal::select(float2(0.0F), float2(1.0F), sense < 0.0F) - float2(sense.x * overhang, 0.0F);
        const float2 inverse = safe_div(float2(1.0F), travel);

        struct Cursor {
            float row;
            float at;
            float last;
            Held value;
        };

        const auto opened = [&](const float row, const Held held) {
            const float2 times = travel.y != 0.0F ? metal::saturate((row + float2(0.0F, 1.0F) - start.y) * inverse.y) : float2(0.0F, 1.0F);
            const float2 x = start.x + travel.x * times;
            const float2 ends = metal::clamp(metal::floor(float2(metal::min(x.x, x.y) - overhang, metal::max(x.x, x.y) + overhang)), columns.x, columns.y);
            return sense.x > 0.0F ? Cursor{row, ends.x, ends.y, held} : Cursor{row, ends.y, ends.x, held};
        };
        const auto advanced = [&](const uint, const Cursor prior) {
            const Held held = step(float2(prior.at, prior.row), prior.value);
            return prior.at != prior.last ? Cursor{prior.row, prior.at + sense.x, prior.last, held} : prior.row != rows.y ? opened(prior.row + sense.y, held) : Cursor{-1.0F, 0.0F, 0.0F, held};
        };
        const auto pending = [&](const Cursor held) {
            const float2 entry = (float2(held.at, held.row) + boundary - start) * inverse;
            return held.row >= 0.0F && continuing(held.value, metal::max3(entry.x, entry.y, 0.0F));
        };
        return fold(Steps<most>(inside ? visits : 0.0F), opened(rows.x, initial), advanced, pending).value;
    }
};

struct Prism_form {
    float2 heading;
    float2 count;
    float2 half_size;
    float2 turn;
    float2 half_turn;
    float apothem;
    float swing;
    float corner;

    static auto of(const effect_transition_scene& scene, const effect_transition_prisms& settings, const Transition_location at) -> Prism_form {
        const float2 heading = bearing(settings.angle);
        const float2 counted = effect_transition_counted(settings.count, at.extent);
        const float2 count = metal::clamp(metal::floor(metal::abs(heading.y) > metal::abs(heading.x) ? counted.yx : counted), 1.0F, float(effect_transition_limit_prisms));
        const float2 half_size = extent_along(heading, at.half_size()) / count;
        const float half_angle = 0.5F * settings.turn;
        const float2 half_turn = bearing(half_angle);
        const float thickness = metal::min(metal::max(scene.stock.thickness, at.step().y), 2.0F * half_size.x);
        const float apothem = metal::max(half_size.x * half_turn.x / half_turn.y, 0.5F * thickness);
        const float swing = metal::length(float2(half_size.x, apothem));
        return {heading, count, half_size, bearing(settings.turn), half_turn, apothem, swing, metal::precise::atan2(half_size.x, apothem)};
    }

    auto across() const -> float2 { return float2(-heading.y, heading.x); }

    auto upright(const float2 facing) const -> float3 { return float3(heading * facing.y, facing.x); }

    auto indices(const uint2 cell) const -> uint2 { return metal::abs(heading.y) > metal::abs(heading.x) ? cell.yx : cell; }

    auto home(const float2 cell) const -> float2 { return rotation(heading) * ((2.0F * cell + 1.0F - count) * half_size); }

    auto cell(const float2 point) const -> float2 { return 0.5F * (point * rotation(heading) / half_size + count); }

    auto swept(const float2 angles, const float arc) const -> float3 {
        const auto ends = [&](const float angle) {
            const float2 front = bearing(angle);
            const float2 back = front * rotation(turn);
            const float2 sine = metal::abs(float2(front.y, back.y));
            const float2 cosine(front.x, back.x);
            const float2 width = apothem * sine + half_size.x * metal::abs(cosine);
            const float2 low = apothem * cosine - half_size.x * sine;
            const float2 high = apothem * cosine + half_size.x * sine;
            return float3(metal::max(width.x, width.y), metal::min(low.x, low.y), metal::max(high.x, high.y));
        };
        const float3 first = ends(angles.x);
        const auto through = [&] {
            const float3 last = ends(angles.y);
            const float4 corners(corner, -corner, corner - arc, -corner - arc);
            const auto crossed = [&](const float axis) { return metal::any(corners + angles.x <= axis && corners + angles.y >= axis); };
            const float width = crossed(0.5F * M_PI_F) || crossed(-0.5F * M_PI_F) ? swing : metal::max(first.x, last.x);
            const float low = crossed(M_PI_F) || crossed(-M_PI_F) ? -swing : metal::min(first.y, last.y);
            return float3(width, low, crossed(0.0F) ? swing : metal::max(first.z, last.z));
        };
        return angles.x == angles.y ? first : through();
    }
};

struct Prism {
    const Prism_form* form;
    float3 center;
    float2 facing;

    auto bounds() const -> Solid_bounds { return {center, metal::length(float2(form->swing, form->half_size.y))}; }

    auto cut(const Ray ray) const -> Solid_hit {
        const float2 back = facing * rotation(form->turn);
        const float2 middle = facing * rotation(form->half_turn);
        const auto project = [&](const float3 point) {
            const float3 along = metal::dot(form->heading, point.xy) * float3(facing.y, back.y, middle.y);
            return float4(along + point.z * float3(facing.x, back.x, middle.x), metal::dot(form->across(), point.xy));
        };
        const float4 origin = project(ray.origin - center);
        const float4 rates = project(ray.direction);
        const float height = form->apothem * form->half_turn.x;
        const float radius = form->half_size.x * form->half_turn.y;
        const float4 upper = float4(form->apothem, form->apothem, height + radius, form->half_size.y) - origin;
        const float2 lower = float2(height - radius, -form->half_size.y) - origin.zw;
        const bool4 parallel = rates == 0.0F;
        const bool outside = metal::any(parallel && upper < 0.0F) || metal::any(parallel.zw && lower > 0.0F);
        const float4 inverse = 1.0F / metal::select(rates, float4(1.0F), parallel);
        const float4 high = upper * inverse;
        const float2 low = lower * inverse.zw;
        const float4 entered = metal::select(metal::select(float4(-INFINITY, -INFINITY, low), high, rates < 0.0F), float4(-INFINITY), parallel);
        const float4 left = metal::select(metal::select(float4(INFINITY, INFINITY, low), high, rates > 0.0F), float4(INFINITY), parallel);
        const float near = metal::max(metal::max3(entered.x, entered.y, entered.z), entered.w);
        const float far = metal::min(metal::min3(left.x, left.y, left.z), left.w);
        const uint face = near == entered.x ? 0U : near == entered.y ? 1U : 2U;
        const float3 normal = near == entered.w && near != entered.z && face == 2U ? float3(form->across(), 0.0F) : form->upright(face == 0U ? facing : face == 1U ? back : middle);
        return {.normal = metal::dot(normal, ray.direction) > 0.0F ? -normal : normal, .near = near, .far = outside ? -INFINITY : far, .face = face};
    }

    auto source(const float3 point, const uint face) const -> float2 {
        const float3 offset = point - center;
        const float2 shown = face == 1U ? facing * rotation(form->turn) : facing;
        return center.xy + form->heading * metal::dot(offset, form->upright(float2(-shown.y, shown.x))) + form->across() * metal::dot(offset.xy, form->across());
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pictures>
[[gnu::always_inline]] static inline auto prism_delay(
    const effect_transition_scene& scene, const effect_transition_prisms& settings, const Transition_location at, const uint2 index, const Pictures& pictures) -> float {
    const Prism_form form = Prism_form::of(scene, settings, at);
    const auto field = Wipe_field<Pictures>::of(scene.wipe, scene.frame.seed, at, pictures);
    const float2 home = form.home(float2(form.indices(index)));
    return field(with<&Transition_location::uv>(at, at.frame_uv(home)));
}

template <uint Columns_per_boundary = 3U, typename Pictures, typename Wait>
[[gnu::always_inline]] static inline auto prisms_drawn(
    const effect_transition_scene& scene, const effect_transition_prisms& settings, const Prism_form& form, const Transition_location at, const Pictures& pictures, const Wait wait) -> float4 {
    const effect_transition_light& light = scene.light;
    const float stagger = scene.timing.stagger;
    const float bottom = at.half_size().y;
    const float away = at.excursion() * settings.recede;
    const float rest = -away - form.apothem;
    const float wall = rest - form.swing;
    const auto turned = [&](const float delay) { return eased(metal::saturate((at.progress - delay) / (1.0F - stagger)), float2(scene.timing.ease)); };
    const auto rise = [&](const float time) { return 4.0F * settings.lift * time * (1.0F - time); };
    const float2 times(turned(stagger), turned(0.0F));
    const float3 swept = form.swept(times * settings.turn, settings.turn);
    const float overhang = 0.5F * metal::max(swept.x / form.half_size.x - 1.0F, 0.0F);
    const float2 heights = rest + swept.yz + float2(metal::min(rise(times.x), rise(times.y)), rise(metal::clamp(0.5F, times.x, times.y)));
    const auto placed = [&](const float2 cell) -> Prism {
        const float2 home = form.home(cell);
        const float time = turned(stagger > 0.0F ? stagger * wait(cell, home) : 0.0F);
        return {&form, float3(home, rise(time) + rest), bearing(time * settings.turn)};
    };
    const auto along = [&](const Ray ray, const float2 ends) { return Cell_path<Columns_per_boundary>{form.cell(place_at(ray, ends.x)), form.cell(place_at(ray, ends.y)), form.count, overhang}; };
    const auto visible = [&](const Ray ray, const float2 ends) {
        const auto path = along(ray, ends);
        const auto walk = [&](const auto initial, const auto step) {
            const auto closer = [&](const auto held, const float entry) { return ray.origin.z - metal::mix(ends.x, ends.y, entry) < held.hit.near; };
            return path(initial, [&](const float2 cell, const auto held) { return step(placed(cell), held); }, closer);
        };
        return nearest<Prism>(walk, ray);
    };
    const Lamp lamp = Lamp::of(light);
    const auto sunlight = [&] {
        const float sine = metal::sin(0.5F * lamp.radius);
        return shading::basis(lamp.direction) * Sample_point{at.lens}.cap(2.0F * sine * sine);
    };
    const float3 direction = lamp.radius > 0.0F ? sunlight() : lamp.direction;
    const auto occluded = [&](const float3 point, const float2 origin) {
        const Ray ray{point, direction};
        const auto blocked = [&] {
            const auto cast = [&](const float2 cell, const bool) {
                const Prism solid = placed(cell);
                const auto crossed = [&] {
                    const Solid_hit hit = solid.cut(ray);
                    return hit.far > metal::max(hit.near, 0.0F);
                };
                return metal::any(solid.center.xy != origin) && solid.bounds().passed(ray).margin >= 0.0F && crossed();
            };
            return along(ray, metal::max(point.z, heights))(false, cast, [](const bool held, const float) { return !held; });
        };
        return lamp.depth > 0.0F && direction.z > 0.0F && point.z < heights.y && blocked() ? lamp.depth : 0.0F;
    };
    const auto shown = [&](const Traced<Prism> found, const float3 view, const auto print) -> Sheet_layer {
        const float crowd = metal::any(form.count > 1.0F) ? metal::saturate((-away - found.point.z) / (-away - wall)) : 0.0F;
        const Sheet_view seen{
            .normal = found.hit.normal,
            .ways = sheet_ways(form.heading, form.upright(float2(-found.solid.facing.y, found.solid.facing.x)), float3(form.across(), 0.0F)),
            .toward = view,
            .opacity = 1.0F - left(scene.camera.dissolve, at.progress),
            .sun = 1.0F - occluded(found.point, found.solid.center.xy),
            .sky = 1.0F - light.shadow * crowd
        };
        return print([&](const float2 uv, const metal::float2x2 steps) -> Sheet_layer {
            const auto bare = [&] { return found.hit.face == 1U ? pictures.second(uv, steps) : float4(scene.stock.edge.rgb, 1.0F); };
            return found.hit.face == 0U ? sheet_layer(scene, at, uv, steps, seen, pictures)
                                        : Sheet_layer{.color = lit(scene, bare(), seen.normal, seen.toward, seen.sun, seen.sky), .passing = float4(0.0F)};
        });
    };
    const float perspective = Eye_ray::clear_of(settings.lift + form.swing - form.apothem, scene.camera.perspective / at.side);
    const Eye_ray sight = Eye_ray::through(at, perspective, at.jitter);
    const bool floored = settings.mirror > 0.0F && perspective > 0.0F && sight.at(wall).y > bottom;
    const float receiver = floored ? (1.0F - bottom / sight.point.y) / perspective : wall;
    const Ray falling = sight.falling(1.0F + heights.y + away);
    const Traced<Prism> found = visible(falling, float2(heights.y, metal::clamp(receiver, heights.x, heights.y)));
    const bool met = found.hit.met() && found.point.z >= receiver;
    const Sheet_layer sheet = met ? shown(found, sight.toward(), [&](const auto picture) { return printed(at, perspective, found, picture); }) : Sheet_layer{};
    const auto background = [&] {
        const float3 beyond = sight.at(receiver);
        const float4 ground = settings.ground;
        const float4 behind = source_over(ground.a < 1.0F ? metal::mix(pictures.first(at.uv), pictures.second(at.uv), at.progress) : float4(0.0F), premultiply(ground));
        const float4 stood = dimmed(behind, sheet.left * occluded(beyond, float2(INFINITY)));
        const auto reflected = [&] {
            const float3 flip(1.0F, -1.0F, 1.0F);
            const auto reflected_point = [&](const float3 point) { return float3(point.x, 2.0F * bottom - point.y, point.z); };
            const Ray bounced{beyond, -sight.rising() * flip};
            const Traced<Prism> image = visible(bounced, float2(metal::clamp(beyond.z, heights.x, heights.y), heights.x));
            const auto print = [&](const auto picture) {
                const auto source = [&](const Eye_ray eye) {
                    const float3 point = eye.met(image.hit.normal * flip, reflected_point(image.point));
                    return image.solid.source(reflected_point(point), image.hit.face);
                };
                return printed(at, perspective, source, picture);
            };
            const auto seen = [&] { return shown(image, -metal::normalize(bounced.direction), print); };
            return image.hit.met() ? source_over(stood, seen().color * fresnel_schlick(metal::saturate(-sight.toward().y), settings.mirror)) : stood;
        };
        return floored && beyond.z > heights.x ? reflected() : stood;
    };
    return sheet.before(background);
}

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_prisms& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const Prism_form form = Prism_form::of(scene, settings, at);
    const auto field = Wipe_field<Pictures>::of(scene.wipe, scene.frame.seed, at, pictures);
    return prisms_drawn(scene, settings, form, at, pictures, [&](const float2, const float2 home) { return field(with<&Transition_location::uv>(at, at.frame_uv(home))); });
}

#endif
