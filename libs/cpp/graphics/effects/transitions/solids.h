#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "fronts.h"
#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "scene.h"
#include "wipe.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SOLIDS]

struct Solid_hit {
    float3 normal = float3(0.0F);
    float near = -INFINITY;
    float far = INFINITY;
    float2 slant = float2(1.0F);
    uint face = 0U;

    auto cut(const Ray ray, const float3 plane, const float distance, const uint id) const -> Solid_hit {
        const float rate = metal::dot(plane, ray.direction);
        const float gap = distance - metal::dot(plane, ray.origin);
        const float inverse = rate != 0.0F ? 1.0F / rate : 0.0F;
        const float at = gap * inverse;
        const bool entered = rate < 0.0F && at > near;
        const bool left = rate > 0.0F && at < far;
        const bool missed = rate == 0.0F && gap < 0.0F;
        return {
            metal::select(normal, plane, bool3(entered)),
            metal::select(near, at, entered),
            metal::select(metal::select(far, at, left), -INFINITY, missed),
            metal::select(slant, float2(metal::abs(inverse)), bool2(entered, left)),
            metal::select(face, id, entered)
        };
    }

    auto between(const Ray ray, const float3 plane, const float2 distances, const uint2 ids) const -> Solid_hit { return cut(ray, plane, distances.x, ids.x).cut(ray, -plane, distances.y, ids.y); }

    auto met() const -> bool { return far > near && near > 0.0F; }

    auto margin() const -> float { return (far - near) / (slant.x + slant.y); }

    auto closest() const -> float { return (near * slant.y + far * slant.x) / (slant.x + slant.y); }
};

struct Bounds_pass {
    float along;
    float radius;
    float margin;
    float sweep;
};

struct Solid_bounds {
    float3 center;
    float radius;
    float sweep = 0.0F;

    auto passed(const Ray ray) const -> Bounds_pass {
        const float3 offset = center - ray.origin;
        const float along = metal::dot(offset, ray.direction) / metal::length_squared(ray.direction);
        return {along, radius, radius - metal::distance(offset, along * ray.direction), sweep};
    }
};

template <typename Solid>
struct Traced {
    Solid solid;
    Solid_hit hit;
    float3 point;
};

struct Eye_ray {
    float2 point;
    float perspective;
    float2 slope;

    static auto clear_of(const float height, const float perspective) -> float {
        constexpr float nearest = 0.9F;
        return metal::min(perspective, nearest / metal::max(height, FLT_EPSILON));
    }

    auto beside(const float2 offset) const -> Eye_ray { return {point + offset, perspective, slope - perspective * offset}; }

    static auto through(const effect_transition_scene& scene, const Transition_location at, const float height = 0.0F) -> Eye_ray;

    auto at(const float height) const -> float3 { return float3(point + slope * height, height); }

    auto rising() const -> float3 { return float3(slope, 1.0F); }

    auto falling(const float top) const -> Ray { return {at(1.0F / metal::max(perspective, 1.0F / top)), -rising()}; }

    auto toward() const -> float3 { return metal::normalize(rising()); }

    auto met(const float3 normal, const float3 place) const -> float3 { return at(safe_div(metal::dot(normal, place - float3(point, 0.0F)), metal::dot(normal, rising()))); }
};

struct Lamp {
    float3 direction;
    float radius;
    float depth;

    static auto of(const effect_transition_light& light, const float share = 1.0F) -> Lamp {
        const float3 direction = safe_normalize(light.direction.xyz);
        return {direction, metal::clamp(light.direction.w, 0.0F, metal::max(direction.z, 0.0F)), light.shadow * share};
    }

    MEANING("Lamp whose shadow goes with the sheet that casts it") static auto leaving(const effect_transition_scene& scene, const float progress) -> Lamp {
        constexpr float fading = 0.2F;
        return of(scene.light, metal::smoothstep(0.0F, fading, 1.0F - progress) * (1.0F - faded(scene.camera.dissolve.leaving, progress, 0.0F)));
    }

    auto travel(const float height) const -> float { return height / metal::max(direction.z, FLT_EPSILON); }

    auto slide(const float height) const -> float2 { return direction.xy * travel(height); }

    auto blur(const float distance, const float footprint) const -> float { return metal::max(distance, 0.0F) * radius + footprint; }

    auto reached(const Bounds_pass pass, const float footprint) const -> float { return pass.margin + blur(pass.along + pass.radius, footprint + pass.sweep); }

    auto shaded(const float margin, const float distance, const float footprint) const -> float { return depth * metal::smoothstep(-1.0F, 1.0F, margin / blur(distance, footprint)); }
};

// --- [PRISMS]

struct Prism_form {
    float2 heading;
    float2 half_size;
    float2 turn;
    float2 half_turn;
    float apothem;
    float swing;

    static auto of(const float2 heading, const float2 half_size, const float angle, const float thickness) -> Prism_form {
        const float2 half_turn = bearing(0.5F * angle);
        const float apothem = metal::max(half_size.x * half_turn.x / half_turn.y, 0.5F * thickness);
        return {heading, half_size, bearing(angle), half_turn, apothem, metal::length(float2(half_size.x, apothem))};
    }

    auto across() const -> float2 { return float2(-heading.y, heading.x); }

    auto upright(const float2 facing) const -> float3 { return float3(heading * facing.y, facing.x); }

    auto along(const float2 facing) const -> float3 { return upright(float2(-facing.y, facing.x)); }
};

struct Prism {
    const Prism_form* form;
    float3 center;
    float2 facing;
    float2 home MEANING("Place on the picture its middle bears");

    auto bounds() const -> Solid_bounds { return {center, metal::length(float2(form->swing, form->half_size.y))}; }

    auto breadth(const float3 direction) const -> float { return 2.0F * (form->apothem + metal::abs(metal::dot(form->upright(facing), direction)) * form->half_size.x); }

    auto cut(const Ray ray) const -> Solid_hit {
        const Ray local{ray.origin - center, ray.direction};
        const float height = form->apothem * form->half_turn.x;
        const float radius = form->half_size.x * form->half_turn.y;
        return Solid_hit{}
            .cut(local, form->upright(facing), form->apothem, 0U)
            .cut(local, form->upright(facing * rotation(form->turn)), form->apothem, 1U)
            .between(local, form->upright(facing * rotation(form->half_turn)), float2(radius + height, radius - height), uint2(2U))
            .between(local, float3(form->across(), 0.0F), float2(form->half_size.y), uint2(2U));
    }

    auto source(const float3 point, const uint face) const -> float2 {
        const float3 offset = point - center;
        return home + form->heading * metal::dot(offset, form->along(face == 1U ? facing * rotation(form->turn) : facing)) + form->across() * metal::dot(offset.xy, form->across());
    }

    auto seen(const Solid_hit hit, const float3 toward, const float sun, const float sky) const -> Sheet_view {
        return {.normal = hit.normal, .ways = Sheet_view::ways_along(form->heading, form->along(facing)), .toward = toward, .reverse = hit.face != 0U, .sun = sun, .sky = sky};
    }
};

struct Cell_path {
    float2 start;
    float2 finish;
    float2 count;
    float overhang;

    template <typename Held, typename Step, typename Continue>
    [[gnu::always_inline]] auto operator()(const Held initial, const Step step, const Continue continuing) const -> Held {
        constexpr uint side = effect_transition_limit_prisms;
        constexpr uint columns_a_row = 3U;
        constexpr uint most = side + columns_a_row * (side - 1U);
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

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto pupil(const effect_transition_camera& camera, const Transition_location at) -> float2 {
    const auto sampled = [&] {
        const float squeeze = camera.iris.squeeze > 0.0F ? camera.iris.squeeze : 1.0F;
        return iris_point(with<&imaging_iris::circumradius, &imaging_iris::squeeze>(camera.iris, camera.defocus * at.excursion(), squeeze), at.lens);
    };
    return camera.defocus > 0.0F ? sampled() : float2(0.0F);
}

inline auto Eye_ray::through(const effect_transition_scene& scene, const Transition_location at, const float height) -> Eye_ray {
    const float perspective = clear_of(height, scene.camera.perspective / at.side);
    const float2 point = at.point() + at.jitter * at.step();
    const float2 tilt = pupil(scene.camera, at) / at.side;
    return {point - tilt * scene.camera.focus, perspective, tilt - point * perspective};
}

template <typename Place, typename Shown>
[[gnu::always_inline]] static inline auto printed(const Transition_location at, const Eye_ray sight, const Place place, const Shown shown) {
    const auto source = [&](const float2 offset) { return at.frame_uv(place(sight.beside((offset - at.jitter) * at.step()))); };
    const float2 center = source(float2(0.0F));
    return shown(center, metal::float2x2(source(float2(1.0F, 0.0F)) - center, source(float2(0.0F, 1.0F)) - center));
}

static inline auto extent_along(const float2 heading, const float2 half_size) -> float2 { return float2(metal::dot(metal::abs(heading), half_size), metal::dot(metal::abs(heading.yx), half_size)); }

// --- [SOLIDS]

template <typename Solid, typename Walk>
[[gnu::always_inline]] static inline auto nearest(const Walk walk, const Ray ray) -> Traced<Solid> {
    const Traced<Solid> found = walk(Traced<Solid>{{}, {.near = INFINITY, .far = -INFINITY}, float3(0.0F)}, [&](const Solid solid, const Traced<Solid> held) {
        const Solid_hit hit = solid.bounds().passed(ray).margin >= 0.0F ? solid.cut(ray) : held.hit;
        return hit.met() && hit.near < held.hit.near ? Traced<Solid>{solid, hit, held.point} : held;
    });
    return {found.solid, found.hit, ray.origin + found.hit.near * ray.direction};
}

template <typename Walk>
[[gnu::always_inline]] static inline auto shaded(const Walk walk, const Lamp lamp, const float3 point, const float footprint) -> float {
    return walk(0.0F, [&](const auto solid, const float held) {
        const Ray ray{point, lamp.direction};
        const Bounds_pass pass = solid.bounds().passed(ray);
        const float farthest = pass.along + pass.radius;
        const auto cast = [&] {
            const Solid_hit hit = solid.cut(ray);
            const float distance = metal::clamp(hit.closest(), pass.along - pass.radius, farthest);
            const float hidden = metal::saturate(0.5F * solid.breadth(lamp.direction) / lamp.blur(distance, footprint + pass.sweep));
            return distance > 0.0F ? hidden * lamp.shaded(metal::min(hit.margin(), pass.margin), distance, footprint + pass.sweep) : 0.0F;
        };
        return farthest > 0.0F && lamp.reached(pass, footprint) > 0.0F ? metal::max(held, cast()) : held;
    });
}

template <typename Solid, typename Shown>
[[gnu::always_inline]] static inline auto printed(const Transition_location at, const Eye_ray sight, const Traced<Solid> found, const Shown shown) {
    return printed(at, sight, [&](const Eye_ray eye) { return found.solid.source(eye.met(found.hit.normal, found.point), found.hit.face); }, shown);
}

template <typename Pictures>
static inline auto second_behind(
    const effect_transition_scene& scene, const Transition_location& at, const Eye_ray sight, const float height, const Sheet_layer sheet, const float shade, const Pictures& pictures) -> float4 {
    const auto shown = [&](const float2 uv, const metal::float2x2 steps) { return pictures.second(uv + sheet.beyond, steps); };
    return bared(scene, at, printed(at, sight, [&](const Eye_ray eye) { return eye.at(height).xy; }, shown), shade);
}

// --- [PRISMS]

static inline auto place_at(const Ray ray, const float height) -> float2 { return ray.origin.xy + ray.direction.xy * safe_div(height - ray.origin.z, ray.direction.z); }

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_prisms& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const effect_transition_light& light = scene.light;
    const float2 heading = bearing(settings.angle);
    const float2 squared(settings.count.x, settings.count.y > 0.0F ? settings.count.y : settings.count.x * at.extent.y / at.extent.x + 0.5F);
    const float2 count = metal::clamp(metal::floor(metal::abs(heading.y) > metal::abs(heading.x) ? squared.yx : squared), 1.0F, float(effect_transition_limit_prisms));
    const float2 half_size = extent_along(heading, at.half_size()) / count;
    const Prism_form form = Prism_form::of(heading, half_size, settings.turn, metal::min(metal::max(scene.stock.thickness, at.step().y), 2.0F * half_size.x));
    const auto field = Wipe_field<Pictures>::of(scene.wipe, scene.frame.seed, at, pictures, scene.timing.seconds * scene.timing.stagger);
    const float stagger = scene.timing.stagger;
    const float away = at.excursion() * settings.recede;
    const float rest = -away - form.apothem;
    const float wall = rest - form.swing;
    const float highest = rest + form.swing + settings.lift;
    const float overhang = 0.5F * (form.swing * metal::sin(metal::min(1.5F * settings.turn, 0.5F * M_PI_F)) / half_size.x - 1.0F);
    const auto placed = [&](const float2 cell) -> Prism {
        const float2 home = rotation(heading) * ((2.0F * cell + 1.0F - count) * half_size);
        const float delay = stagger > 0.0F ? stagger * field(with<&Transition_location::uv>(at, at.frame_uv(home))) : 0.0F;
        const float time = eased(metal::saturate((at.progress - delay) / (1.0F - stagger)), float2(scene.timing.ease));
        return {&form, float3(home, 4.0F * settings.lift * time * (1.0F - time) + rest), bearing(time * settings.turn), home};
    };
    const auto along = [&](const Ray ray, const float2 ends) -> Cell_path {
        const auto cell = [&](const float height) { return 0.5F * (place_at(ray, height) * rotation(heading) / half_size + count); };
        return {cell(ends.x), cell(ends.y), count, overhang};
    };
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
        return graphics::shading::basis(lamp.direction) * Sample_point{at.lens}.cap(2.0F * sine * sine);
    };
    const float3 direction = lamp.radius > 0.0F ? sunlight() : lamp.direction;
    const auto occluded = [&](const float3 point, const float2 origin) {
        const Ray ray{point, direction};
        const auto cast = [&](const float2 cell, const bool) {
            const Prism solid = placed(cell);
            const auto crossed = [&] {
                const Solid_hit hit = solid.cut(ray);
                return hit.far > metal::max(hit.near, 0.0F);
            };
            return metal::any(solid.home != origin) && solid.bounds().passed(ray).margin >= 0.0F && crossed();
        };
        const auto blocked = [&] { return along(ray, metal::max(point.z, float2(wall, highest)))(false, cast, [](const bool held, const float) { return !held; }); };
        return lamp.depth > 0.0F && direction.z > 0.0F && point.z < highest && blocked() ? lamp.depth : 0.0F;
    };
    const auto shown = [&](const Traced<Prism> found, const float3 view, const auto print) -> Sheet_layer {
        const float crowd = metal::any(count > 1.0F) ? metal::saturate((-away - found.point.z) / (-away - wall)) : 0.0F;
        const Sheet_view seen = found.solid.seen(found.hit, view, 1.0F - occluded(found.point, found.solid.home), 1.0F - light.shadow * crowd);
        return print([&](const float2 uv, const metal::float2x2 steps) -> Sheet_layer {
            const auto bare = [&] { return found.hit.face == 1U ? pictures.second(uv, steps) : float4(scene.stock.edge.rgb, 1.0F); };
            return found.hit.face == 0U ? sheet_layer(scene, at, uv, steps, seen, pictures)
                                        : Sheet_layer{.color = lit(scene, bare(), seen.normal, seen.toward, seen.sun, seen.sky), .passing = float4(0.0F)};
        });
    };
    const float bottom = at.half_size().y;
    const Eye_ray sight = Eye_ray::through(scene, at, settings.lift + form.swing - form.apothem);
    const bool floored = settings.mirror > 0.0F && sight.slope.y < 0.0F && sight.at(wall).y > bottom;
    const float receiver = floored ? (bottom - sight.point.y) / sight.slope.y : wall;
    const Traced<Prism> found = visible(sight.falling(1.0F + highest + away), float2(highest, metal::clamp(receiver, wall, highest)));
    const bool met = found.hit.met() && found.point.z >= receiver;
    const Sheet_layer sheet = met ? shown(found, sight.toward(), [&](const auto picture) { return printed(at, sight, found, picture); }) : Sheet_layer{};
    return sheet.before([&] {
        const float3 beyond = sight.at(receiver);
        const float4 ground = settings.ground;
        const float4 behind = source_over(ground.a < 1.0F ? metal::mix(pictures.first(at.uv), pictures.second(at.uv), at.progress) : float4(0.0F), premultiply(ground));
        const float4 stood = dimmed(behind, sheet.left * occluded(beyond, float2(INFINITY)));
        const auto reflected = [&] {
            const float3 flip(1.0F, -1.0F, 1.0F);
            const auto reflected_point = [&](const float3 point) { return float3(point.x, 2.0F * bottom - point.y, point.z); };
            const Ray bounced{beyond, -sight.rising() * flip};
            const Traced<Prism> image = visible(bounced, float2(metal::clamp(beyond.z, wall, highest), wall));
            const auto print = [&](const auto picture) {
                const auto source = [&](const Eye_ray eye) { return image.solid.source(reflected_point(eye.met(image.hit.normal * flip, reflected_point(image.point))), image.hit.face); };
                return printed(at, sight, source, picture);
            };
            const auto seen = [&] { return shown(image, -metal::normalize(bounced.direction), print); };
            return image.hit.met() ? source_over(stood, seen().color * fresnel_schlick(metal::saturate(-sight.toward().y), settings.mirror)) : stood;
        };
        return floored && beyond.z > wall ? reflected() : stood;
    });
}

// --- [PANELS]

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_panels& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const Lamp lamp = Lamp::leaving(scene, at.progress);
    const float2 heading = bearing(settings.angle);
    const float2 whole = extent_along(heading, at.half_size());
    const bool folded = settings.folded != 0U;
    const bool swinging = !folded && settings.swing > 0.0F;
    const float leaves = folded ? 2.0F : metal::clamp(metal::floor(settings.count), 1.0F, swinging ? 2.0F : float(effect_transition_limit_folds));
    const float width = 2.0F * whole.x / leaves;
    const Prism_form form = Prism_form::of(heading, float2(0.5F * width, whole.y), M_PI_F, metal::max(scene.stock.thickness, at.step().y));
    const float thickened = 2.0F * form.apothem * at.progress;
    const float2 bend = bearing(at.progress * metal::max(settings.swing, 0.5F * M_PI_F));
    const float deepest = swinging || folded ? 0.0F : width * bend.y;
    const auto creased = [&](const uint index) -> Prism {
        const float2 facing = bearing(-M_PI_F * at.progress * float(index));
        const float2 home = heading * (width * (float(index) - 0.5F));
        const float3 center = form.along(facing) * (width * (float(index) - 0.5F)) - form.apothem * form.upright(facing);
        return {&form, center, facing, home};
    };
    const auto leaf = [&](const uint index) -> Prism {
        const float place = float(index) + 0.5F;
        const float side = swinging ? (index == 0U && leaves > 1.0F ? -1.0F : 1.0F) : 1.0F - 2.0F * float(index & 1U);
        const float middle = swinging ? side * (whole.x + thickened - 0.5F * width * bend.x) : whole.x + leaves * thickened - (leaves - place) * width * bend.x;
        const float2 facing(bend.x, side * bend.y);
        return {&form, float3(heading * middle, 0.5F * width * bend.y * (swinging ? 1.0F : -1.0F)) - form.apothem * form.upright(facing), facing, heading * (place * width - whole.x)};
    };
    const auto walk = [&](const auto initial, const auto step) {
        return fold(Steps<effect_transition_limit_folds>(leaves), initial, [&](const uint index, const auto held) { return step(folded ? creased(index) : leaf(index), held); });
    };
    const auto occluded = [&](const float3 point, const float3 normal) { return shaded(walk, lamp, point + normal * at.step().y, at.step().y); };
    const float height = folded ? 2.0F * form.swing : swinging ? width : 0.0F;
    const Eye_ray sight = Eye_ray::through(scene, at, height);
    const Traced<Prism> found = nearest<Prism>(walk, sight.falling(1.0F + height));
    const auto shown = [&] {
        const float valley = swinging || folded ? 0.0F : metal::saturate(-found.point.z / width);
        const Sheet_view seen = found.solid.seen(found.hit, sight.toward(), 1.0F - occluded(found.point, found.hit.normal), 1.0F - scene.light.shadow * valley);
        const auto source = [&](const Eye_ray eye) { return found.solid.source(eye.met(found.hit.normal, found.point), 0U); };
        return printed(at, sight, source, [&](const float2 uv, const metal::float2x2 steps) { return sheet_layer(scene, at, uv, steps, seen, pictures); });
    };
    const Sheet_layer sheet = found.hit.met() ? shown() : Sheet_layer{};
    return sheet.before([&] {
        const float depth = settings.recede * (1.0F - at.progress) * (1.0F - at.progress);
        const float2 place = sight.at(-depth).xy;
        const float shade = sheet.left * occluded(float3(place, -metal::max(depth, deepest)), float3(0.0F, 0.0F, 1.0F));
        return metal::all(metal::abs(place) <= at.half_size()) ? second_behind(scene, at, sight, -depth, sheet, shade, pictures) : bared(scene, at, scene.frame.surround, shade);
    });
}

#endif
