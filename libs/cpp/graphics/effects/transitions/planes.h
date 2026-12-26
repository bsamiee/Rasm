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

    auto between(const shading::Ray_segment ray, const float3 plane, const float2 distances, const uint2 faces) const -> Solid_hit {
        const float rate = metal::dot(plane, ray.direction);
        const float2 interval = float2(-distances.y, distances.x) - metal::dot(plane, ray.origin);
        const auto crossed = [&] {
            const float inverse = 1.0F / rate;
            const bool forward = rate > 0.0F;
            const float2 ends = (forward ? interval : interval.yx) * inverse;
            const bool closer = ends.x > near;
            return Solid_hit{
                closer ? (forward ? -plane : plane) : normal,
                metal::max(near, ends.x),
                metal::min(far, ends.y),
                metal::select(slant, float2(metal::abs(inverse)), bool2(closer, ends.y < far)),
                closer ? (forward ? faces.y : faces.x) : face
            };
        };
        return rate != 0.0F ? crossed() : interval.x > 0.0F || interval.y < 0.0F ? with<&Solid_hit::far>(*this, -INFINITY) : *this;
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

template <uint Columns_per_boundary>
struct Cell_path {
    float2 start;
    float2 finish;
    float2 count;
    float overhang;

    template <typename Held, typename Step, typename Continue>
    auto operator()(const Held initial, const Step step, const Continue continuing) const -> Held {
        constexpr uint side = shader_transition_limit_prisms;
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
[[gnu::always_inline]] static inline auto nearest(const Walk walk, const shading::Ray_segment ray) -> Traced<Solid> {
    const Traced<Solid> found = walk(Traced<Solid>{{}, {.near = INFINITY, .far = -INFINITY}, float3(0.0F)}, [&](const Solid solid, const Traced<Solid> held) {
        const Solid_hit hit = solid.bounds().passed(ray).margin >= 0.0F ? solid.cut(ray) : held.hit;
        return hit.met() && hit.near < held.hit.near ? Traced<Solid>{solid, hit, held.point} : held;
    });
    return {found.solid, found.hit, ray.origin + found.hit.near * ray.direction};
}

template <typename Walk>
[[gnu::always_inline]] static inline auto shaded(const Walk walk, const Lamp lamp, const float3 point, const float footprint) -> float {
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
[[gnu::always_inline]] static inline auto printed(const Transition_location at, const float perspective, const Traced<Solid> found, const Shown shown) -> float4 {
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
    float corner;

    static auto of(const shader_prism_transition& settings, const Transition_location at) -> Prism_form {
        const float2 heading = bearing(settings.angle);
        const float2 count = metal::clamp(metal::floor(metal::abs(heading.y) > metal::abs(heading.x) ? settings.count.yx : settings.count), 1.0F, float(shader_transition_limit_prisms));
        const float2 half_size = extent_along(heading, at.half_size()) / count;
        const float half_angle = 0.5F * settings.turn;
        const float2 half_turn = bearing(half_angle);
        const float thickness = metal::min(metal::max(settings.thickness, at.step().y), 2.0F * half_size.x);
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

    auto cut(const shading::Ray_segment ray) const -> Solid_hit {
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

template <typename Pictures>
[[gnu::always_inline]] static inline auto prism_delay(const shader_prism_transition& settings, const Transition_location at, const uint2 index, const Pictures& pictures) -> float {
    const Prism_form form = Prism_form::of(settings, at);
    const auto field = Order_field<Pictures>::of(settings.order, settings.frame.seed, at, pictures);
    const float2 home = form.home(float2(form.indices(index)));
    return field(with<&Transition_location::uv>(at, at.frame_uv(home)));
}

template <uint Columns_per_boundary = 3U, typename Pictures, typename Wait>
[[gnu::always_inline]] static inline auto prisms_drawn(const shader_prism_transition& settings, const Prism_form& form, const Transition_location at, const Pictures& pictures, const Wait wait)
    -> float4 {
    const shader_transition_light& light = settings.light;
    const float bottom = at.half_size().y;
    const float away = at.excursion() * settings.recede;
    const float rest = -away - form.apothem;
    const float wall = rest - form.swing;
    const auto turned = [&](const float delay) { return metal::saturate((at.progress - delay) / (1.0F - settings.stagger)); };
    const auto rise = [&](const float time) { return 4.0F * settings.lift * time * (1.0F - time); };
    const float2 times(turned(settings.stagger), turned(0.0F));
    const float3 swept = form.swept(times * settings.turn, settings.turn);
    const float overhang = 0.5F * metal::max(swept.x / form.half_size.x - 1.0F, 0.0F);
    const float2 heights = rest + swept.yz + float2(metal::min(rise(times.x), rise(times.y)), rise(metal::clamp(0.5F, times.x, times.y)));
    const auto placed = [&](const float2 cell) -> Prism {
        const float2 home = form.home(cell);
        const float time = turned(settings.stagger > 0.0F ? settings.stagger * wait(cell, home) : 0.0F);
        return {&form, float3(home, rise(time) + rest), bearing(time * settings.turn)};
    };
    const auto along = [&](const shading::Ray_segment ray, const float2 ends) {
        return Cell_path<Columns_per_boundary>{form.cell(place_at(ray, ends.x)), form.cell(place_at(ray, ends.y)), form.count, overhang};
    };
    const auto visible = [&](const shading::Ray_segment ray, const float2 ends) {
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
        const shading::Ray_segment ray{point, direction};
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
    const auto shown = [&](const Traced<Prism> found, const float3 view, const auto print) {
        const auto picture = [&](const float2 uv, const metal::float2x2 steps) { return found.hit.face == 1U ? pictures.second(uv, steps) : pictures.first(uv, steps); };
        const float crowd = metal::any(form.count > 1.0F) ? metal::saturate((-away - found.point.z) / (-away - wall)) : 0.0F;
        const float shade = occluded(found.point, found.solid.center.xy);
        return lit(light, found.hit.face == 2U ? settings.side : print(picture), found.hit.normal, view, 1.0F - shade, 1.0F - light.shadow * crowd);
    };
    const float perspective = Eye_ray::clear_of(settings.lift + form.swing - form.apothem, settings.perspective);
    const Eye_ray sight = Eye_ray::through(at, perspective, at.jitter);
    const bool floored = settings.mirror > 0.0F && perspective > 0.0F && sight.at(wall).y > bottom;
    const float receiver = floored ? (1.0F - bottom / sight.point.y) / perspective : wall;
    const shading::Ray_segment falling = sight.falling(1.0F + heights.y + away);
    const Traced<Prism> found = visible(falling, float2(heights.y, metal::clamp(receiver, heights.x, heights.y)));
    const auto background = [&] {
        const float3 beyond = sight.at(receiver);
        const float4 ground = settings.ground;
        const float4 behind = blend_normal_premul(ground.a < 1.0F ? metal::mix(pictures.first(at.uv), pictures.second(at.uv), at.progress) : float4(0.0F), premultiply(ground));
        const float4 stood = dimmed(behind, occluded(beyond, float2(INFINITY)));
        const auto reflected = [&] {
            const float3 flip(1.0F, -1.0F, 1.0F);
            const auto reflected_point = [&](const float3 point) { return float3(point.x, 2.0F * bottom - point.y, point.z); };
            const shading::Ray_segment bounced{beyond, -sight.rising() * flip};
            const Traced<Prism> image = visible(bounced, float2(metal::clamp(beyond.z, heights.x, heights.y), heights.x));
            const auto print = [&](const auto picture) {
                const auto source = [&](const Eye_ray eye) {
                    const float3 point = eye.met(image.hit.normal * flip, reflected_point(image.point));
                    return image.solid.source(reflected_point(point), image.hit.face);
                };
                return printed(at, perspective, source, picture);
            };
            const auto seen = [&] { return shown(image, -metal::normalize(bounced.direction), print); };
            return image.hit.met() ? blend_normal_premul(stood, seen() * fresnel_schlick(metal::saturate(-sight.toward().y), settings.mirror)) : stood;
        };
        return floored && beyond.z > heights.x ? reflected() : stood;
    };
    const bool met = found.hit.met() && found.point.z >= receiver;
    return met ? shown(found, sight.toward(), [&](const auto picture) { return printed(at, perspective, found, picture); }) : background();
}

template <typename Pictures>
[[gnu::always_inline]] inline auto shader_prism_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    const Prism_form form = Prism_form::of(*this, at);
    const auto field = Order_field<Pictures>::of(order, frame.seed, at, pictures);
    return prisms_drawn(*this, form, at, pictures, [&](const float2, const float2 home) { return field(Transition_location{at.frame_uv(home), at.extent, at.pixel}); });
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
[[gnu::always_inline]] inline auto shader_panel_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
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
[[gnu::always_inline]] inline auto shader_page_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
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
