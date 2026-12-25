#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/image_pair.h"
#include "graphics/effects/transitions/orders.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/optics.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Solid_hit {
    float3 normal = float3(0.0F);
    float near = -INFINITY;
    float far = INFINITY;
    float2 slant = float2(1.0F);
    uint face = 0U;

    auto cut(const shading::Ray_segment ray, const float3 plane, const float distance, const uint id) const -> Solid_hit {
        const float rate = metal::dot(plane, ray.direction);
        const float gap = distance - metal::dot(plane, ray.origin);
        const float at = gap / rate;
        const bool entered = rate < 0.0F && at > near;
        const bool left = rate > 0.0F && at < far;
        const bool missed = rate == 0.0F && gap < 0.0F;
        return {
            metal::select(normal, plane, bool3(entered)),
            metal::select(near, at, entered),
            metal::select(metal::select(far, at, left), -INFINITY, missed),
            metal::select(slant, float2(metal::abs(1.0F / rate)), bool2(entered, left)),
            metal::select(face, id, entered)
        };
    }

    auto between(const shading::Ray_segment ray, const float3 plane, const float2 distances, const uint2 faces) const -> Solid_hit {
        return cut(ray, plane, distances.x, faces.x).cut(ray, -plane, distances.y, faces.y);
    }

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

    auto passed(const shading::Ray_segment ray) const -> Bounds_pass {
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

    static auto clear_of(const float height, const float perspective) -> float {
        constexpr float nearest = 0.9F;
        return metal::min(perspective, nearest / metal::max(height, FLT_EPSILON));
    }

    static auto through(const Transition_location at, const float perspective, const float2 offset) -> Eye_ray { return {at.point() + offset * at.step(), perspective}; }

    auto at(const float height) const -> float3 { return float3(point * (1.0F - perspective * height), height); }

    auto rising() const -> float3 { return float3(-point * perspective, 1.0F); }

    auto falling(const float top) const -> shading::Ray_segment { return {at(1.0F / metal::max(perspective, 1.0F / top)), -rising()}; }

    auto toward() const -> float3 { return metal::normalize(rising()); }

    auto met(const float3 normal, const float3 place) const -> float3 { return at(safe_div(metal::dot(normal, place - float3(point, 0.0F)), metal::dot(normal, rising()))); }
};

struct Lamp {
    float3 direction;
    float radius;
    float depth;

    static auto of(const shader_transition_light& light, const float share = 1.0F) -> Lamp {
        const float3 direction = safe_normalize(light.direction.xyz);
        return {direction, metal::clamp(light.direction.w, 0.0F, metal::max(direction.z, 0.0F)), light.shadow * share};
    }

    static auto leaving(const shader_transition_light& light, const float progress) -> Lamp {
        constexpr float fading = 0.2F;
        return of(light, metal::smoothstep(0.0F, fading, 1.0F - progress));
    }

    auto travel(const float height) const -> float { return height / metal::max(direction.z, FLT_EPSILON); }

    auto slide(const float height) const -> float2 { return direction.xy * travel(height); }

    auto blur(const float distance, const float footprint) const -> float { return metal::max(distance, 0.0F) * radius + footprint; }

    auto reached(const Bounds_pass pass, const float footprint) const -> float { return pass.margin + blur(pass.along + pass.radius, footprint + pass.sweep); }

    auto shaded(const float margin, const float distance, const float footprint) const -> float { return depth * metal::smoothstep(-1.0F, 1.0F, margin / blur(distance, footprint)); }
};

struct Cell_path {
    enum : uint { most_slices = 16U, most_rows = 6U };

    float2 start;
    float2 travel;
    float2 reach;
    float2 last;
    float first;
    float sense;
    float slices;
    bool upright;

    static auto between(const float2 from, const float2 to, const float2 widening, const float2 count) -> Cell_path {
        constexpr float farthest = 2.0F;
        const float2 span = to - from;
        const bool upright = metal::abs(span.y) > metal::abs(span.x);
        const auto along = [&](const float2 value) { return upright ? value.yx : value; };
        const float2 start = along(from);
        const float2 travel = along(span);
        const float2 reach = along(metal::min(widening, farthest));
        const float2 last = along(count) - 1.0F;
        const float sense = metal::copysign(1.0F, travel.x);
        const float2 ends = metal::clamp(metal::floor(start.x + float2(-sense * reach.x, travel.x + sense * reach.x)), 0.0F, last.x);
        return {start, travel, reach, last, ends.x, sense, metal::abs(ends.y - ends.x) + 1.0F, upright};
    }

    template <typename Held, typename Step>
    auto operator()(const Held initial, const Step step) const -> Held {
        return fold(Steps<most_slices>(slices), initial, [&](const uint slice, const Held outer) {
            const float column = first + sense * float(slice);
            const float2 moments = metal::saturate(safe_div(float2(column - reach.x, column + 1.0F + reach.x) - start.x, float2(travel.x)));
            const float2 crossed = start.y + travel.y * moments;
            const float2 rows = metal::clamp(metal::floor(float2(metal::min(crossed.x, crossed.y) - reach.y, metal::max(crossed.x, crossed.y) + reach.y)), 0.0F, last.y);
            return fold(Steps<most_rows>(rows.y - rows.x + 1.0F), outer, [&](const uint row, const Held held) {
                const float2 cell(column, rows.x + float(row));
                return step(upright ? cell.yx : cell, held);
            });
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Place, typename Shown>
static inline auto printed(const Transition_location at, const float perspective, const Place place, const Shown shown) -> float4 {
    const auto source = [&](const float2 offset) { return at.frame_uv(place(Eye_ray::through(at, perspective, offset))); };
    const float2 center = source(float2(0.0F));
    return shown(center, metal::float2x2(source(float2(1.0F, 0.0F)) - center, source(float2(0.0F, 1.0F)) - center));
}

static inline auto extent_along(const float2 heading, const float2 half_size) -> float2 { return float2(metal::dot(metal::abs(heading), half_size), metal::dot(metal::abs(heading.yx), half_size)); }

static inline auto place_at(const shading::Ray_segment ray, const float height) -> float2 { return ray.origin.xy + ray.direction.xy * safe_div(height - ray.origin.z, ray.direction.z); }

static inline auto backed(const float4 color, const float4 back) -> float4 { return float4(metal::mix(color.rgb, back.rgb * color.a, back.a), color.a); }

// --- [SOLIDS]

template <typename Solid, typename Walk>
static inline auto nearest(const Walk walk, const shading::Ray_segment ray) -> Traced<Solid> {
    const Traced<Solid> found = walk(Traced<Solid>{{}, {.near = INFINITY, .far = -INFINITY}, float3(0.0F)}, [&](const Solid solid, const Traced<Solid> held) {
        const Solid_hit hit = solid.bounds().passed(ray).margin >= 0.0F ? solid.cut(ray) : held.hit;
        return hit.met() && hit.near < held.hit.near ? Traced<Solid>{solid, hit, held.point} : held;
    });
    return {found.solid, found.hit, ray.origin + found.hit.near * ray.direction};
}

template <typename Walk>
static inline auto shaded(const Walk walk, const Lamp lamp, const float3 point, const float footprint) -> float {
    return walk(0.0F, [&](const auto solid, const float held) {
        const shading::Ray_segment ray{point, lamp.direction};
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
static inline auto printed(const Transition_location at, const float perspective, const Traced<Solid> found, const Shown shown) -> float4 {
    return printed(at, perspective, [&](const Eye_ray eye) { return found.solid.source(eye.met(found.hit.normal, found.point), found.hit.face); }, shown);
}

// --- [PRISMS]

struct Prism_form {
    float2 heading;
    float2 count;
    float2 half_size;
    float2 turn;
    float2 half_turn;
    float apothem;
    float swing;
    float overhang;
    float lowest;

    static auto of(const shader_prism_transition& settings, const Transition_location at) -> Prism_form {
        const float2 heading = bearing(settings.angle);
        const float2 count = metal::max(metal::floor(metal::abs(heading.y) > metal::abs(heading.x) ? settings.count.yx : settings.count), 1.0F);
        const float2 half_size = extent_along(heading, at.half_size()) / count;
        const float half_angle = 0.5F * settings.turn;
        const float2 half_turn = bearing(half_angle);
        const float thickness = metal::max(metal::min(settings.thickness, 2.0F * half_size.x), at.step().y);
        const float apothem = metal::max(half_size.x * half_turn.x / half_turn.y, 0.5F * thickness);
        const float swing = metal::length(float2(half_size.x, apothem));
        const float farthest = settings.turn + half_angle;
        return {
            heading,
            count,
            half_size,
            bearing(settings.turn),
            half_turn,
            apothem,
            swing,
            swing * metal::sin(metal::min(farthest, 0.5F * M_PI_F)) - half_size.x,
            swing * metal::cos(metal::min(farthest, M_PI_F))
        };
    }

    auto across() const -> float2 { return float2(-heading.y, heading.x); }

    auto upright(const float2 facing) const -> float3 { return float3(heading * facing.y, facing.x); }
};

struct Prism {
    const Prism_form* form;
    float3 center;
    float2 facing;

    auto bounds() const -> Solid_bounds { return {center, metal::length(float2(form->swing, form->half_size.y))}; }

    auto breadth(const float3) const -> float { return 2.0F * form->apothem; }

    auto cut(const shading::Ray_segment ray) const -> Solid_hit {
        const shading::Ray_segment local{ray.origin - center, ray.direction};
        const float2 depths = form->half_size.x * form->half_turn.y + float2(1.0F, -1.0F) * form->apothem * form->half_turn.x;
        return Solid_hit{}
            .cut(local, form->upright(facing), form->apothem, 0U)
            .cut(local, form->upright(facing * rotation(form->turn)), form->apothem, 1U)
            .between(local, form->upright(facing * rotation(form->half_turn)), depths, uint2(2U))
            .between(local, float3(form->across(), 0.0F), float2(form->half_size.y), uint2(2U));
    }

    auto source(const float3 point, const uint face) const -> float2 {
        const float3 offset = point - center;
        const float2 shown = face == 1U ? facing * rotation(form->turn) : facing;
        return center.xy + form->heading * metal::dot(offset, form->upright(float2(-shown.y, shown.x))) + form->across() * metal::dot(offset.xy, form->across());
    }
};

template <typename Pictures>
inline auto shader_prism_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    const float2 frame_half = at.half_size();
    const Prism_form form = Prism_form::of(*this, at);
    const metal::float2x2 lattice = rotation(form.heading);
    const Lamp lamp = Lamp::of(light);
    const float away = recede * at.excursion();
    const float rest = -away - form.apothem;
    const float wall = rest - form.swing;
    const auto turned = [&](const float wait) { return metal::saturate((at.progress - wait) / (1.0F - stagger)); };
    const auto rise = [&](const float time) { return 4.0F * lift * time * (1.0F - time); };
    const float latest = turned(stagger);
    const float earliest = turned(0.0F);
    const float low = metal::min(rise(latest), rise(earliest)) + rest + form.lowest;
    const float top = rise(metal::clamp(0.5F, latest, earliest)) + rest + form.swing;
    const auto field = Order_field<Pictures>::of(order, frame.seed, at, pictures);
    const auto placed = [&](const float2 cell) -> Prism {
        const float2 home = lattice * ((2.0F * cell + 1.0F - form.count) * form.half_size);
        const float time = turned(stagger > 0.0F ? stagger * field(Transition_location{at.frame_uv(home), at.extent, at.pixel}) : 0.0F);
        return {&form, float3(home, rise(time) + rest), bearing(time * turn)};
    };
    const auto along = [&](const shading::Ray_segment ray, const float2 heights, const float widening) {
        const auto cell = [&](const float height) { return 0.5F * (place_at(ray, height) * lattice / form.half_size + form.count); };
        const Cell_path path = Cell_path::between(cell(heights.x), cell(heights.y), 0.5F * (float2(form.overhang, 0.0F) + widening) / form.half_size, form.count);
        return [&, path](const auto initial, const auto step) { return path(initial, [&](const float2 place, const auto held) { return step(placed(place), held); }); };
    };
    const auto occluded = [&](const float3 point, const float3 normal) {
        const float3 start = point + normal * at.step().y;
        return shaded(along({start, lamp.direction}, float2(metal::max(start.z, low), metal::max(start.z, top)), lamp.travel(metal::max(top - start.z, 0.0F)) * lamp.radius + at.step().y),
            lamp,
            start,
            at.step().y);
    };
    const auto shown = [&](const Traced<Prism> found, const float3 view, const auto print) {
        const auto picture = [&](const float2 uv, const metal::float2x2 steps) { return found.hit.face == 1U ? pictures.second(uv, steps) : pictures.first(uv, steps); };
        const float crowd = metal::any(form.count > 1.0F) ? metal::saturate((-away - found.point.z) / (-away - wall)) : 0.0F;
        return lit(light, found.hit.face == 2U ? side : print(picture), found.hit.normal, view, 1.0F - occluded(found.point, found.hit.normal), 1.0F - light.shadow * crowd);
    };
    const float walked = 2.0F * float(Cell_path::most_slices / 2U) * metal::min(form.half_size.x, form.half_size.y);
    const float steepest = walked / (metal::length(frame_half) * (lift + 2.0F * form.swing));
    const Eye_ray sight = Eye_ray::through(at, metal::min(Eye_ray::clear_of(lift + form.swing - form.apothem, perspective), steepest), at.jitter);
    const shading::Ray_segment falling = sight.falling(1.0F + top + away);
    const Traced<Prism> found = nearest<Prism>(along(falling, float2(top, low), at.step().y), falling);
    const auto background = [&] {
        const bool floored = mirror > 0.0F && sight.perspective > 0.0F && sight.at(wall).y > frame_half.y;
        const float3 point = sight.at(floored ? (1.0F - frame_half.y / sight.point.y) / sight.perspective : wall);
        const float4 behind = blend_normal_premul(ground.a < 1.0F ? metal::mix(pictures.first(at.uv), pictures.second(at.uv), at.progress) : float4(0.0F), premultiply(ground));
        const float4 stood = dimmed(behind, occluded(point, floored ? float3(0.0F, -1.0F, 0.0F) : float3(0.0F, 0.0F, 1.0F)));
        const auto reflected = [&] {
            const shading::Ray_segment bounced{point, sight.rising() * float3(-1.0F, 1.0F, -1.0F)};
            const Traced<Prism> image = nearest<Prism>(along(bounced, float2(metal::max(point.z, low), low), at.step().y), bounced);
            const auto print = [&](const auto picture) { return picture(at.frame_uv(image.solid.source(image.point, image.hit.face)), metal::float2x2(0.0F)); };
            return image.hit.met() ? blend_normal_premul(stood, shown(image, -metal::normalize(bounced.direction), print) * fresnel_schlick(metal::saturate(-sight.toward().y), mirror)) : stood;
        };
        return floored ? reflected() : stood;
    };
    return found.hit.met() ? shown(found, sight.toward(), [&](const auto picture) { return printed(at, sight.perspective, found, picture); }) : background();
}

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

    auto cut(const shading::Ray_segment ray) const -> Solid_hit {
        const shading::Ray_segment local{ray.origin - origin, ray.direction};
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

template <typename Pictures>
inline auto shader_panel_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    const float3 heading(bearing(angle), 0.0F);
    const float2 whole = extent_along(heading.xy, at.half_size());
    const Lamp lamp = Lamp::leaving(light, at.progress);
    const bool swinging = swing > 0.0F;
    const float leaves = metal::clamp(metal::floor(count), 1.0F, swinging ? 2.0F : float(shader_transition_limit_folds));
    const float3 size(2.0F * whole.x / leaves, whole.y, metal::max(thickness, at.step().y));
    const float2 bend = bearing(at.progress * metal::max(swing, 0.5F * M_PI_F));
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
    const auto among = [&](const shading::Ray_segment ray, const float2 heights, const float widening) {
        const float2 places(metal::dot(place_at(ray, heights.x), heading.xy), metal::dot(place_at(ray, heights.y), heading.xy));
        const float2 reached = float2(metal::min(places.x, places.y), metal::max(places.x, places.y)) + float2(-1.0F, 1.0F) * (size.z + widening);
        const float2 ends = swinging ? float2(0.0F, leaves - 1.0F) : metal::clamp(metal::floor(leaves - (stacked - reached) / metal::max(size.x * bend.x, FLT_EPSILON)), 0.0F, leaves - 1.0F);
        return [&, ends](const auto initial, const auto step) {
            return fold(Steps<shader_transition_limit_folds>(ends.y - ends.x + 1.0F), initial, [&](const uint offset, const auto held) {
                const uint index = uint(ends.x) + offset;
                return step(swinging ? hinged(index) : folded(index), held);
            });
        };
    };
    const auto occluded = [&](const float3 point, const float3 normal) {
        const float3 start = point + normal * at.step().y;
        return shaded(among({start, lamp.direction}, float2(metal::min(start.z, 0.0F), 0.0F), lamp.travel(metal::max(-start.z, 0.0F)) * lamp.radius + at.step().y), lamp, start, at.step().y);
    };
    const Eye_ray sight = Eye_ray::through(at, Eye_ray::clear_of(swinging ? size.x : 0.0F, perspective), at.jitter);
    const shading::Ray_segment falling = sight.falling(1.0F + size.x);
    const Traced<Panel> found = nearest<Panel>(among(falling, float2(-deepest - size.z, 0.0F), at.step().y), falling);
    const auto shown = [&] {
        const float4 picture = printed(at, sight.perspective, found, pictures.first);
        const float valley = swinging ? 0.0F : metal::saturate(-found.point.z / size.x);
        return lit(light, found.hit.face == 0U ? picture : backed(picture, back), found.hit.normal, sight.toward(), 1.0F - occluded(found.point, found.hit.normal), 1.0F - light.shadow * valley);
    };
    const auto opened = [&] {
        const float depth = recede * (1.0F - at.progress) * (1.0F - at.progress);
        const float2 place = sight.at(-depth).xy;
        const float4 picture = metal::all(metal::abs(place) <= at.half_size()) ? printed(at, sight.perspective, [&](const Eye_ray eye) { return eye.at(-depth).xy; }, pictures.second) : frame.surround;
        return dimmed(picture, occluded(float3(place, -metal::max(depth, deepest)), float3(0.0F, 0.0F, 1.0F)));
    };
    return found.hit.met() ? shown() : opened();
}

// --- [PAGES]

struct Page {
    float2 whole;
    float2 origin;
    float2 peel;
    float first;
    float line;
    float radius;

    static auto of(const shader_page_transition& settings, const Transition_location at) -> Page {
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

template <typename Pictures>
inline auto shader_page_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    const Page page = Page::of(*this, at);
    const Lamp lamp = Lamp::leaving(light, at.progress);
    const Eye_ray sight = Eye_ray::through(at, Eye_ray::clear_of(2.0F * radius, perspective), at.jitter);
    const float3 top = sight.at(2.0F * radius);
    const float3 upper = page.curl(sight, 1.0F);
    const float3 lower = page.curl(sight, -1.0F);
    const auto flat = [&](const auto picture) {
        return dimmed(printed(at, sight.perspective, [](const Eye_ray eye) { return eye.point; }, picture), page.cast(lamp, sight.point, light.ambient, at.step().y));
    };
    const auto turned_over = [&] {
        const float4 print = printed(at, sight.perspective, [&](const Eye_ray eye) { return page.over(eye.at(2.0F * radius)); }, pictures.first);
        return lit(light, backed(print, back), float3(0.0F, 0.0F, 1.0F), sight.toward(), 1.0F, 1.0F);
    };
    const auto shaped = [&](const float3 place, const float side) {
        const float turn = page.turn(place);
        const float3 outward = -side * float3(page.peel * metal::sin(turn), metal::cos(turn));
        const auto met = [&](const Eye_ray eye) {
            const float3 near = page.curl(eye, side);
            return page.rolled(present(near.z) ? near : place);
        };
        const float4 print = printed(at, sight.perspective, met, pictures.first);
        return lit(light, side > 0.0F ? backed(print, back) : print, outward, sight.toward(), 1.0F, side > 0.0F ? 1.0F : 1.0F - 0.5F * light.shadow);
    };
    const auto held = [&](const float3 place) { return present(place.z) && page.reach(place.xy) <= page.line && page.inset(page.rolled(place)) >= 0.0F; };
    return page.reach(top.xy) >= page.line && page.inset(page.over(top)) >= 0.0F ? turned_over()
           : held(upper)                                                         ? shaped(upper, 1.0F)
           : held(lower)                                                         ? shaped(lower, -1.0F)
           : page.reach(sight.point) >= page.line                                ? flat(pictures.first)
                                                                                 : flat(pictures.second);
}

#endif
