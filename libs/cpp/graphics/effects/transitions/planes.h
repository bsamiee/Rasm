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
        const Solid_hit entered{plane, at, far, float2(-1.0F / rate, slant.y), id};
        const Solid_hit left{normal, near, at, float2(slant.x, 1.0F / rate), face};
        const Solid_hit missed{normal, near, gap < 0.0F ? -INFINITY : far, slant, face};
        return rate < 0.0F ? (at > near ? entered : *this) : rate > 0.0F ? (at < far ? left : *this) : missed;
    }

    auto met() const -> bool { return far > near && near > 0.0F; }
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

    static auto of(const shader_transition_light& light) -> Lamp { return {safe_normalize(light.direction.xyz), light.direction.w, light.shadow}; }

    auto slide() const -> float2 { return direction.xy / metal::max(direction.z, FLT_EPSILON); }

    auto shaded(const float margin, const float distance, const float footprint) const -> float { return depth * metal::smoothstep(-1.0F, 1.0F, margin / (metal::max(distance, 0.0F) * radius + footprint)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Place, typename Shown>
static inline auto printed(const Transition_location at, const float perspective, const Place place, const Shown shown) -> float4 {
    const auto source = [&](const float2 offset) { return at.frame_uv(place(Eye_ray::through(at, perspective, offset))); };
    const float2 center = source(float2(0.0F));
    return shown(center, metal::float2x2(source(float2(1.0F, 0.0F)) - center, source(float2(0.0F, 1.0F)) - center));
}

static inline auto backed(const float4 color, const float4 back) -> float4 { return float4(metal::mix(color.rgb, back.rgb * color.a, back.a), color.a); }

// --- [SOLIDS]

template <typename Solid, typename Walk>
static inline auto nearest(const Walk walk, const shading::Ray_segment ray) -> Traced<Solid> {
    const Traced<Solid> found = walk(Traced<Solid>{{}, {.near = INFINITY, .far = -INFINITY}, float3(0.0F)}, [&](const Solid solid, const Traced<Solid> held) {
        const Solid_hit hit = solid.cut(ray);
        return hit.met() && hit.near < held.hit.near ? Traced<Solid>{solid, hit, held.point} : held;
    });
    return {found.solid, found.hit, ray.origin + found.hit.near * ray.direction};
}

template <typename Walk>
static inline auto shaded(const Walk walk, const Lamp lamp, const float3 point, const float footprint) -> float {
    return walk(0.0F, [&](const auto solid, const float held) {
        const Solid_hit hit = solid.cut({point, lamp.direction});
        return hit.far > 0.0F ? metal::max(held, lamp.shaded((hit.far - hit.near) / (hit.slant.x + hit.slant.y), hit.near, footprint)) : held;
    });
}

template <typename Solid, typename Shown>
static inline auto printed(const Transition_location at, const float perspective, const Traced<Solid> found, const Shown shown) -> float4 {
    return printed(at, perspective, [&](const Eye_ray eye) { return found.solid.source(eye.met(found.hit.normal, found.point), found.hit.face); }, shown);
}

// --- [PRISMS]

struct Prism_form {
    float2 heading;
    float2 half_size;
    float turn;
    float width;
    float radius;
    float apothem;
    float back;

    static auto of(const shader_prism_transition& settings, const float2 half_size, const float least) -> Prism_form {
        const float2 heading = bearing(settings.angle);
        const float2 half_turn = bearing(0.5F * settings.turn);
        const float width = metal::dot(metal::abs(heading), half_size);
        const float radius = width / half_turn.y;
        return {heading, half_size, settings.turn, width, radius, metal::max(radius * half_turn.x, 0.5F * metal::max(settings.thickness, least)), -radius * metal::cos(settings.turn)};
    }
};

struct Prism {
    Prism_form form;
    float3 center;
    float2 home;
    float turned;

    auto normal(const float angle) const -> float3 {
        const float2 side = bearing(turned - angle);
        return float3(form.heading * side.y, side.x);
    }

    auto tangent(const float angle) const -> float3 { return normal(angle - 0.5F * M_PI_F); }

    auto across() const -> float2 { return float2(-form.heading.y, form.heading.x); }

    auto cut(const shading::Ray_segment ray) const -> Solid_hit {
        const shading::Ray_segment local{ray.origin - center, ray.direction};
        const Solid_hit faced = Solid_hit{}.cut(local, normal(0.0F), form.apothem, 0U).cut(local, normal(form.turn), form.apothem, 1U).cut(local, normal(0.5F * form.turn + M_PI_F), form.back, 2U);
        const auto edged = [&](const Solid_hit held, const float2 axis, const float reach) {
            const float share = metal::dot(axis, form.heading);
            const float3 plane = tangent(0.0F) * share + float3(across() * metal::dot(axis, across()), 0.0F);
            const float distance = reach + metal::abs(share) * (form.radius - form.width);
            return held.cut(local, plane, distance, 2U).cut(local, -plane, distance, 2U);
        };
        return edged(edged(faced, float2(1.0F, 0.0F), form.half_size.x), float2(0.0F, 1.0F), form.half_size.y);
    }

    auto source(const float3 point, const uint face) const -> float2 {
        const float3 offset = point - center;
        return home + form.heading * metal::dot(offset, tangent(face == 1U ? form.turn : 0.0F)) + across() * metal::dot(offset.xy, across());
    }
};

template <typename Pictures>
inline auto shader_prism_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    constexpr uint widest = 6U;
    const float2 whole = at.half_size();
    const Prism_form form = Prism_form::of(*this, whole / count, at.step().y);
    const Lamp lamp = Lamp::of(light);
    const float away = recede * at.excursion();
    const float top = lift + metal::max(form.radius - form.apothem, 0.0F) - away;
    const float wall = -away - form.radius - form.apothem;
    const auto field = Order_field<Pictures>::of(order, frame.seed, at, pictures);
    const auto placed = [&](const float2 cell) -> Prism {
        const float2 home = (2.0F * cell + 1.0F) * form.half_size - whole;
        const float wait = stagger > 0.0F ? stagger * field(order, Transition_location{at.frame_uv(home), at.extent, at.pixel}) : 0.0F;
        const float time = metal::saturate((at.progress - wait) / (1.0F - stagger));
        return {form, float3(home, 4.0F * lift * time * (1.0F - time) - away - form.apothem), home, time * turn};
    };
    const auto along = [&](const shading::Ray_segment ray, const float low, const float high, const float widening) {
        const auto cell = [&](const float height, const float reach) {
            const float2 place = ray.origin.xy + ray.direction.xy * safe_div(height - ray.origin.z, ray.direction.z);
            return metal::clamp(metal::floor((place + reach + whole) / (2.0F * form.half_size)), float2(0.0F), count - 1.0F);
        };
        const float reach = form.radius - form.width + widening;
        const float2 first = metal::min(cell(low, -reach), cell(high, -reach));
        const uint2 span = metal::min(uint2(metal::max(cell(low, reach), cell(high, reach)) - first) + 1U, widest);
        return [&, first, span](const auto initial, const auto step) {
            return fold(Steps<widest * widest>(span.x * span.y), initial, [&](const uint index, const auto held) { return step(placed(first + float2(uint2(index % span.x, index / span.x))), held); });
        };
    };
    const auto occluded = [&](const float3 point, const float3 normal) {
        const float3 start = point + normal * at.step().y;
        return shaded(along({start, lamp.direction}, point.z, top, metal::max(top - point.z, 0.0F) / metal::max(lamp.direction.z, FLT_EPSILON) * lamp.radius + at.step().y), lamp, start, at.step().y);
    };
    const auto shown = [&](const Traced<Prism> found, const float3 view, const auto print) {
        const auto picture = [&](const float2 uv, const metal::float2x2 steps) { return found.hit.face == 1U ? pictures.second(uv, steps) : pictures.first(uv, steps); };
        const float crowd = metal::any(count > 1.0F) ? metal::saturate((-away - found.point.z) / (-away - wall)) : 0.0F;
        return lit(light, found.hit.face == 2U ? side : print(picture), found.hit.normal, view, 1.0F - occluded(found.point, found.hit.normal), 1.0F - light.shadow * crowd);
    };
    const Eye_ray sight = Eye_ray::through(at, perspective, at.jitter);
    const shading::Ray_segment falling = sight.falling(1.0F + top + away);
    const Traced<Prism> found = nearest<Prism>(along(falling, wall, top, 0.0F), falling);
    const auto background = [&] {
        const bool floored = mirror > 0.0F && sight.at(wall).y > whole.y;
        const float3 point = sight.at(floored ? (1.0F - whole.y / sight.point.y) / perspective : wall);
        const float4 behind = blend_normal_premul(ground.a < 1.0F ? metal::mix(pictures.first(at.uv), pictures.second(at.uv), at.progress) : float4(0.0F), premultiply(ground));
        const float4 stood = dimmed(behind, occluded(point, floored ? float3(0.0F, -1.0F, 0.0F) : float3(0.0F, 0.0F, 1.0F)));
        const auto reflected = [&] {
            const shading::Ray_segment bounced{point, sight.rising() * float3(-1.0F, 1.0F, -1.0F)};
            const Traced<Prism> image = nearest<Prism>(along(bounced, wall, point.z, 0.0F), bounced);
            const auto print = [&](const auto picture) { return picture(at.frame_uv(image.solid.source(image.point, image.hit.face)), metal::float2x2(0.0F)); };
            return image.hit.met() ? blend_normal_premul(stood, shown(image, -metal::normalize(bounced.direction), print) * fresnel_schlick(metal::saturate(-sight.toward().y), mirror)) : stood;
        };
        return floored ? reflected() : stood;
    };
    return found.hit.met() ? shown(found, sight.toward(), [&](const auto picture) { return printed(at, perspective, found, picture); }) : background();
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

    auto cut(const shading::Ray_segment ray) const -> Solid_hit {
        const shading::Ray_segment local{ray.origin - origin, ray.direction};
        const float3 side(across(), 0.0F);
        const Solid_hit faced = Solid_hit{}.cut(local, normal, 0.0F, 0U).cut(local, -normal, size.z, 1U);
        return faced.cut(local, along, size.x, 1U).cut(local, -along, 0.0F, 1U).cut(local, side, size.y, 1U).cut(local, -side, size.y, 1U);
    }

    auto source(const float3 point, const uint) const -> float2 {
        const float3 offset = point - origin;
        return heading * (home + sense * metal::dot(offset, along)) + across() * metal::dot(offset.xy, across());
    }
};

template <typename Pictures>
inline auto shader_panel_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    const float3 heading(bearing(angle), 0.0F);
    const float2 whole(metal::dot(metal::abs(heading.xy), at.half_size()), metal::dot(metal::abs(heading.yx), at.half_size()));
    const Lamp lamp = Lamp::of(light);
    const bool swinging = swing > 0.0F;
    const float leaves = metal::clamp(metal::floor(count), 1.0F, swinging ? 2.0F : float(shader_transition_limit_folds));
    const float3 size(2.0F * whole.x / leaves, whole.y, metal::max(thickness, at.step().y));
    const float2 bend = bearing(at.progress * (swinging ? swing : 0.5F * M_PI_F));
    const auto hinged = [&](const uint index) -> Panel {
        const float side = index == 0U && leaves > 1.0F ? -1.0F : 1.0F;
        const float3 outward = side * heading;
        return {outward * (whole.x + size.z * at.progress), float3(-outward.xy * bend.x, bend.y), float3(outward.xy * bend.y, bend.x), size, heading.xy, side * whole.x, -side};
    };
    const auto folded = [&](const uint index) -> Panel {
        const float rise = (index & 1U) == 0U ? -1.0F : 1.0F;
        const float start = whole.x + leaves * size.z * at.progress - (leaves - float(index)) * size.x * bend.x;
        return {float3(heading.xy * start, -0.5F * (1.0F + rise) * size.x * bend.y), float3(heading.xy * bend.x, rise * bend.y), float3(-rise * heading.xy * bend.y, bend.x), size, heading.xy, float(index) * size.x - whole.x, 1.0F};
    };
    const auto every = [&](const auto initial, const auto step) {
        return fold(Steps<shader_transition_limit_folds>(leaves), initial, [&](const uint index, const auto held) { return step(swinging ? hinged(index) : folded(index), held); });
    };
    const auto occluded = [&](const float3 point, const float3 normal) { return shaded(every, lamp, point + normal * at.step().y, at.step().y); };
    const Eye_ray sight = Eye_ray::through(at, perspective, at.jitter);
    const Traced<Panel> found = nearest<Panel>(every, sight.falling(1.0F + size.x));
    const auto shown = [&] {
        const float4 picture = printed(at, perspective, found, pictures.first);
        const float valley = swinging ? 0.0F : metal::saturate(-found.point.z / size.x);
        return lit(light, found.hit.face == 0U ? picture : backed(picture, back), found.hit.normal, sight.toward(), 1.0F - occluded(found.point, found.hit.normal), 1.0F - light.shadow * valley);
    };
    const auto opened = [&] {
        const float depth = recede * (1.0F - at.progress) * (1.0F - at.progress);
        const float2 place = sight.at(-depth).xy;
        const float4 picture = metal::all(metal::abs(place) <= at.half_size()) ? printed(at, perspective, [&](const Eye_ray eye) { return eye.at(-depth).xy; }, pictures.second) : frame.surround;
        return dimmed(picture, occluded(float3(place, -metal::max(depth, swinging ? 0.0F : size.x * bend.y)), float3(0.0F, 0.0F, 1.0F)));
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
        const float2 peel = rotation(settings.angle) * metal::normalize(-origin);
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

    auto cast(const Lamp lamp, const float2 place, const float ambient, const bool resting, const float footprint) const -> float {
        const float distance = line - reach(place);
        const float height = 2.0F * radius;
        const float slope = metal::dot(lamp.slide(), peel);
        const float travel = height / metal::max(lamp.direction.z, FLT_EPSILON);
        const float3 crossed(place + lamp.slide() * height, height);
        const float flap = metal::min(inset(over(crossed)), reach(crossed.xy) - line);
        const float beside = inset(rolled(float3(laid(line - radius, place), radius)));
        const float roll = metal::min(radius - metal::abs(slope * radius - distance) * metal::rsqrt(1.0F + slope * slope), beside);
        const float direct = metal::max(lamp.shaded(flap, travel, footprint), lamp.shaded(roll, 0.5F * travel, footprint));
        const float gap = metal::max(line - M_PI_F * radius - first, 0.0F) + distance;
        const float covered = gap > 0.0F ? 0.5F + 0.5F * gap / metal::length(float2(gap, height)) : height * height / (4.0F * gap * gap + height * height);
        const float open = distance > 0.0F ? radius * radius / (distance * distance + radius * radius) : 1.0F;
        const float present_roll = ramp(line - first, radius) * metal::smoothstep(0.0F, radius, beside + radius);
        return metal::mix(direct, lamp.depth * present_roll * (resting ? covered : open), ambient);
    }
};

template <typename Pictures>
inline auto shader_page_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    const Page page = Page::of(*this, at);
    const Lamp lamp = Lamp::of(light);
    const Eye_ray sight = Eye_ray::through(at, perspective, at.jitter);
    const float3 top = sight.at(2.0F * radius);
    const float3 upper = page.curl(sight, 1.0F);
    const float3 lower = page.curl(sight, -1.0F);
    const auto flat = [&](const auto picture, const bool resting) {
        return dimmed(printed(at, perspective, [](const Eye_ray eye) { return eye.point; }, picture), page.cast(lamp, sight.point, light.ambient, resting, at.step().y));
    };
    const auto turned_over = [&] {
        const float4 print = printed(at, perspective, [&](const Eye_ray eye) { return page.over(eye.at(2.0F * radius)); }, pictures.first);
        return lit(light, backed(print, back), float3(0.0F, 0.0F, 1.0F), sight.toward(), 1.0F, 1.0F);
    };
    const auto shaped = [&](const float3 place, const float side) {
        const float turn = page.turn(place);
        const float3 outward = -side * float3(page.peel * metal::sin(turn), metal::cos(turn));
        const auto met = [&](const Eye_ray eye) {
            const float3 near = page.curl(eye, side);
            return page.rolled(present(near.z) ? near : place);
        };
        const float4 print = printed(at, perspective, met, pictures.first);
        return lit(light, side > 0.0F ? backed(print, back) : print, outward, sight.toward(), 1.0F, side > 0.0F ? 1.0F : 1.0F - 0.5F * light.shadow);
    };
    const auto held = [&](const float3 place) { return present(place.z) && page.reach(place.xy) <= page.line && page.inset(page.rolled(place)) >= 0.0F; };
    return page.reach(top.xy) >= page.line && page.inset(page.over(top)) >= 0.0F ? turned_over()
           : upper.z >= radius && held(upper)                                    ? shaped(upper, 1.0F)
           : lower.z < radius && held(lower)                                     ? shaped(lower, -1.0F)
           : page.reach(sight.point) >= page.line                                ? flat(pictures.first, true)
                                                                                 : flat(pictures.second, false);
}

#endif
