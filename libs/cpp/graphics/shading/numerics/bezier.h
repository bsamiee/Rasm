#pragma once

#ifdef __METAL_VERSION__

#include <metal_stdlib>

#include "graphics/shading/primitives.h"
#include "iteration.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto determinant(const float2 a, const float2 b) -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float product = a.y * b.x;
    return metal::fma(a.x, b.y, -product) + metal::fma(-a.y, b.x, product);
}

struct Quadratic_equation {
    float quadratic;
    float half_linear;
    float constant_term;
};

static inline auto quadratic_roots(const Quadratic_equation equation, const float discriminant) -> float2 {
#pragma METAL fp math_mode(safe)
    const float q = -equation.half_linear - metal::copysign(metal::precise::sqrt(metal::max(discriminant, 0.0F)), equation.half_linear);
    const float root = q / equation.quadratic;
    const float conjugate = discriminant > 0.0F && q != 0.0F ? equation.constant_term / q : root;
    return metal::copysign(1.0F, equation.half_linear) > 0.0F ? float2(root, conjugate) : float2(conjugate, root);
}

template <typename Speed>
[[gnu::always_inline]] static inline auto traveled_length(const float2 range, const Speed speed) -> float {
    constexpr float2 nodes(0.3399810436F, 0.8611363116F);
    constexpr float2 node_shares(0.6521451549F, 0.3478548451F);
    const float half_width = 0.5F * (range.y - range.x);
    const float middle = 0.5F * (range.x + range.y);
    const auto speeds = [&](const float node) { return speed(middle - half_width * node) + speed(middle + half_width * node); };
    return half_width * metal::dot(node_shares, float2(speeds(nodes.x), speeds(nodes.y)));
}

// --- [TYPES] ---------------------------------------------------------------------------

// --- [QUADRATICS]

template <typename T>
struct Quadratic_sample {
    T position;
    T tangent;
};

struct Quadratic_nearest {
    float2 offset;
    float parameter;
};

struct Polyline_nearest {
    float squared MEANING("Square of the distance to the path, infinite before any segment") = INFINITY;
    float aside = 0.0F;
    float side MEANING("1 left of the path, -1 right of it") = 1.0F;
    float run MEANING("Way along the path to the nearest place") = 0.0F;
    float share MEANING("Share of its segment before that place") = 0.0F;
    uint segment = 0U;
    float2 offset MEANING("Way from that place to the point") = float2(0.0F);
    float2 heading = float2(1.0F, 0.0F);

    auto against(const float2 at, const float3 from, const float3 to, const uint index) const -> Polyline_nearest {
        constexpr float level = 0x1p-12F;
        const float2 edge = to.xy - from.xy;
        const float2 reach = at - from.xy;
        const float span = metal::length_squared(edge);
        const float along = metal::saturate(safe_div(metal::dot(reach, edge), span));
        const float2 beside = reach - along * edge;
        const float found = metal::length_squared(beside);
        const float inverse = metal::rsqrt(metal::max(span, FLT_MIN));
        const float turned = wedge(edge, reach) * inverse;
        const bool nearer = found < squared * (1.0F - level) || (found <= squared * (1.0F + level) && metal::abs(turned) > aside);
        return nearer && span > 0.0F ? Polyline_nearest{found, metal::abs(turned), turned < 0.0F ? -1.0F : 1.0F, metal::mix(from.z, to.z, along), along, index, beside, edge * inverse} : *this;
    }
};

struct Quadratic_arc {
    float2 start;
    float2 control;
    float2 end;

    template <typename T>
    static auto sampled(const T t, const T start, const T control, const T end, const T origin = T(0.0F)) -> Quadratic_sample<T> {
#pragma METAL fp math_mode(safe)
        const T first = control - start;
        const T last = end - control;
        const auto near_start = t <= 0.5F;
        const T delta = metal::select(t - 1.0F, t, near_start);
        const T direction = metal::select(last, first, near_start);
        const T tangent = metal::fma(last - first, delta, direction);
        return {metal::fma(direction + tangent, delta, metal::select(end, start, near_start) - origin), tangent};
    }

    static auto parameters(const float4 first, const float4 middle, const float4 last, const float4 target) -> float4 {
#pragma METAL fp math_mode(safe)
        const float4 travel = target - first;
        const float4 rise = middle - first;
        const float4 heading = metal::sign(last - first);
        const float4 reach = rise + heading * metal::precise::sqrt(metal::max(rise * rise + ((last - middle) - rise) * travel, 0.0F));
        const float4 inner = travel / metal::select(reach, float4(1.0F), reach == 0.0F);
        const float4 ended = metal::select(metal::saturate(inner), float4(1.0F), heading * (target - last) >= 0.0F);
        return metal::select(metal::select(ended, float4(0.0F), heading * travel <= 0.0F), float4(target > first), heading == 0.0F);
    }

    auto parameters(const uint axis, const float4 target) const -> float4 { return parameters(float4(start[axis]), float4(control[axis]), float4(end[axis]), target); }

    auto at(const float t) const -> float2 { return sampled(float2(t), start, control, end).position; }

    auto velocity(const float t) const -> float2 { return 2.0F * sampled(float2(t), start, control, end).tangent; }

    auto length(const float2 range) const -> float {
        return traveled_length(range, [&](const float t) { return metal::length(velocity(t)); });
    }

    auto between(const float2 range) const -> Quadratic_arc { return {at(range.x), metal::mix(metal::mix(start, control, range.x), metal::mix(control, end, range.x), range.y), at(range.y)}; }

    auto winding(const float2 point) const -> int {
#pragma METAL fp math_mode(safe)
        const float2 from = start - point;
        const float2 to = end - point;
        const float2 first = control - start;
        const float2 last = end - control;
        const bool3 above(from.y > 0.0F, control.y - point.y > 0.0F, to.y > 0.0F);
        const bool2 crossed(metal::any(above.xy && !above.yz), metal::any(!above.xy && above.yz));
        const auto chord = [&] {
            const int step = int(above.x) - int(above.z);
            return float(step) * determinant(from, to) < 0.0F ? step : 0;
        };
        const auto curved = [&] {
            const float bend = last.y - first.y;
            const float discriminant = determinant(float2(first.y, bend), float2(from.y, first.y));
            const float2 t = bend == 0.0F ? float2(-0.5F * (from.y / first.y)) : quadratic_roots({bend, first.y, from.y}, discriminant);
            const bool2 right = sampled(metal::saturate(t), float2(start.x), float2(control.x), float2(end.x), float2(point.x)).position > 0.0F && crossed;
            return discriminant >= 0.0F ? int(right.x) - int(right.y) : 0;
        };
        return metal::any(crossed) ? (determinant(first, last) == 0.0F ? chord() : curved()) : 0;
    }

    [[gnu::always_inline]] auto closest(const float2 point) const -> Quadratic_nearest {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        constexpr float rounding = 4.0F * FLT_EPSILON;
        const float2 from = start - point;
        const float2 first = control - start;
        const float2 bend = (end - control) - first;
        const float2 chord = end - start;
        const float squared = metal::length_squared(bend);
        const float length = metal::length_squared(chord);
        const auto sample = [&](const float t) { return sampled(float2(t), start, control, end, point); };
        const auto curved = [&] {
            const auto slope = [&](const float t) {
                const auto held = sample(t);
                return metal::dot(held.position, held.tangent);
            };
            const auto nearer = [&](const float2 held, const float t) {
                const float distance = metal::length_squared(sample(t).position);
                return distance < held.y ? float2(t, distance) : held;
            };
            const float mixed = metal::dot(first, bend);
            const float constant_term = (2.0F * metal::length_squared(first) + metal::dot(from, bend)) / 3.0F;
            const float3 coefficients = float3(squared, mixed, constant_term) / metal::max3(squared, metal::abs(mixed), metal::abs(constant_term));
            const float discriminant = determinant(coefficients.yx, coefficients.zy);
            const auto inflections = [&] {
                const float2 roots = metal::saturate(quadratic_roots({coefficients.x, coefficients.y, coefficients.z}, discriminant));
                return float2(metal::min(roots.x, roots.y), metal::max(roots.x, roots.y));
            };
            const float2 turns = discriminant > 0.0F && coefficients.x > 0.0F ? inflections() : float2(0.0F);
            const auto minimum = [&](const float2 held, const float2 range) {
                const auto stepped = [&](const uint, const float4 root) {
                    const float t = root.z;
                    const auto place = sample(t);
                    const float value = metal::dot(place.position, place.tangent);
                    const float rate = metal::fma(2.0F, metal::length_squared(place.tangent), metal::dot(place.position, bend));
                    const float2 span = value < 0.0F ? float2(t, root.y) : float2(root.x, t);
                    const float newton = t - value / rate;
                    const float next = newton >= span.x && newton <= span.y ? newton : 0.5F * (span.x + span.y);
                    return float4(span, next, metal::abs(next - t));
                };
                const auto solved = [&] {
                    constexpr float settled = 0x1p-20F;
                    const float4 begun(range, 0.5F * (range.x + range.y), 1.0F);
                    return nearer(held, fold(Steps<12U>(), begun, stepped, [](const float4 root) { return root.w > settled; }).z);
                };
                return range.x < range.y && slope(range.x) < 0.0F && slope(range.y) > 0.0F ? solved() : held;
            };
            const float2 ends = nearer(float2(0.0F, metal::length_squared(from)), 1.0F);
            const float2 candidates = turns.x < turns.y ? nearer(nearer(ends, turns.x), turns.y) : ends;
            return minimum(minimum(candidates, float2(0.0F, turns.x)), float2(turns.y, 1.0F)).x;
        };
        const float parameter = squared > rounding * rounding * length ? curved() : length > 0.0F ? metal::saturate(-metal::dot(from, chord) / length) : 0.0F;
        return {sample(parameter).position, parameter};
    }

    template <uint Most, typename Arc>
    [[gnu::always_inline]] static auto signed_distance(const Steps<Most> steps, const float2 point, const float reach, const Arc arc_at) -> float {
        struct Nearest {
            float squared;
            int winding;
        };

        const auto nearest = fold(steps, Nearest{reach * reach, 0}, [&](const uint index, const Nearest held) __attribute__((always_inline)) {
            const Quadratic_arc arc = arc_at(index);
            const float2 low = metal::min3(arc.start, arc.control, arc.end) - point;
            const float2 high = metal::max3(arc.start, arc.control, arc.end) - point;
            const bool crossed = high.x > 0.0F && low.y <= 0.0F && high.y > 0.0F;
            const bool within = metal::length_squared(metal::max(metal::max(low, -high), 0.0F)) < held.squared;
            return Nearest{within ? metal::min(held.squared, metal::length_squared(arc.closest(point).offset)) : held.squared, held.winding + (crossed ? arc.winding(point) : 0)};
        });
        return metal::copysign(metal::sqrt(nearest.squared), nearest.winding == 0 ? 1.0F : -1.0F);
    }
};

// --- [CUBICS]

struct Boundary {
    float2 point;
    float2 heading;

    static auto beside(const float2 center, const float2 along, const float reach) -> float2 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        return center + reach * float2(-along.y, along.x);
    }
};

struct Cubic_curve {
    float2 start;
    float2 start_control;
    float2 end_control;
    float2 end;
    float4 weights = float4(1.0F);

    static auto placed(const metal::float4x3 controls) -> Cubic_curve {
        return {
            controls[0].xy / controls[0].z,
            controls[1].xy / controls[1].z,
            controls[2].xy / controls[2].z,
            controls[3].xy / controls[3].z,
            float4(controls[0].z, controls[1].z, controls[2].z, controls[3].z)
        };
    }

    auto controls() const -> metal::float4x3 {
        return metal::float4x3(float3(weights.x * start, weights.x), float3(weights.y * start_control, weights.y), float3(weights.z * end_control, weights.z), float3(weights.w * end, weights.w));
    }

    auto extended() const -> bool { return metal::any(start != end) || metal::any(start != start_control) || metal::any(end != end_control); }

    auto straight() const -> bool {
        const float2 chord = end - start;
        const float limit = metal::length_squared(chord) * 0x1p-20F;
        return metal::any(chord != 0.0F) && metal::abs(wedge(chord, start_control - start)) <= limit && metal::abs(wedge(chord, end_control - start)) <= limit
               && metal::dot(start_control - start, chord) >= 0.0F && metal::dot(end - end_control, chord) >= 0.0F && metal::dot(end_control - start_control, chord) >= 0.0F;
    }

    auto evened() const -> Cubic_curve {
        const float2 third = (end - start) / 3.0F;
        return straight() ? Cubic_curve{start, start + third, end - third, end, float4(1.0F)} : *this;
    }

    auto weighted_at(const float t) const -> float3 {
        const metal::float4x3 held = controls();
        const float3 middle = metal::mix(held[1], held[2], t);
        return metal::mix(metal::mix(metal::mix(held[0], held[1], t), middle, t), metal::mix(middle, metal::mix(held[2], held[3], t), t), t);
    }

    auto weighted_velocity(const float t) const -> float3 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const metal::float4x3 held = controls();
        const float3 middle = held[2] - held[1];
        return 3.0F * metal::mix(metal::mix(held[1] - held[0], middle, t), metal::mix(middle, held[3] - held[2], t), t);
    }

    auto at(const float t) const -> float2 {
        const float3 here = weighted_at(t);
        return t <= 0.0F ? start : t >= 1.0F ? end : here.xy / here.z;
    }

    auto velocity(const float t) const -> float2 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float3 moving = weighted_velocity(t);
        return (moving.xy - moving.z * at(t)) / weighted_at(t).z;
    }

    auto acceleration(const float t) const -> float2 {
        const metal::float4x3 held = controls();
        const float3 turning = 6.0F * metal::mix((held[2] - held[1]) - (held[1] - held[0]), (held[3] - held[2]) - (held[2] - held[1]), t);
        return (turning.xy - 2.0F * weighted_velocity(t).z * velocity(t) - turning.z * at(t)) / weighted_at(t).z;
    }

    auto direction(const float t) const -> float2 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float2 along = velocity(t);
        const float2 chord = end - start;
        const float least = FLT_EPSILON * metal::max3(metal::length_squared(chord), metal::length_squared(start_control - start), metal::length_squared(end_control - end));
        const auto limiting = [&] {
            const float2 near = t < 0.5F ? end_control - start : end - start_control;
            return safe_normalize(metal::length_squared(near) > least ? near : chord);
        };
        const float2 unit = metal::length_squared(along) > least ? metal::normalize(along) : limiting();
        return metal::any(unit != 0.0F) ? unit : float2(1.0F, 0.0F);
    }

    auto parallel(const float t, const float reach, const float slope = 0.0F) const -> Boundary {
#pragma METAL fp math_mode(safe)
        const float2 along = direction(t);
        const float2 moving = velocity(t);
        const float speed = metal::length(moving);
        const float bend = straight() || speed == 0.0F ? 0.0F : wedge(moving, acceleration(t)) / (speed * speed * speed);
        const float progress = 1.0F - bend * reach;
        const float2 moved = present(progress) ? progress * along + slope * float2(-along.y, along.x) : along;
        return {Boundary::beside(at(t), along, reach), metal::any(moved != 0.0F) ? moved : along};
    }

    auto between(const float2 range) const -> Cubic_curve {
        const float third = (range.y - range.x) / 3.0F;
        const float3 from = weighted_at(range.x);
        const float3 to = weighted_at(range.y);
        return placed(metal::float4x3(from, from + third * weighted_velocity(range.x), to - third * weighted_velocity(range.y), to));
    }

    auto length(const float2 range) const -> float {
        return traveled_length(range, [&](const float t) { return metal::length(velocity(t)); });
    }
};

struct Cubic_lengths {
    static constexpr constant uint pieces = 8U;

    Cubic_curve curve;
    metal::array<float, pieces + 1U> traveled;

    static auto place(const uint piece) -> float { return float(piece) / float(pieces); }

    static auto of(const Cubic_curve curve) -> Cubic_lengths {
        const bool straight = curve.straight();
        metal::array<float, pieces + 1U> traveled{};
        each(Steps<pieces>(), [&](const uint piece) {
            const float2 range(place(piece), place(piece + 1U));
            traveled[piece + 1U] = traveled[piece] + (straight ? metal::distance(curve.at(range.x), curve.at(range.y)) : curve.length(range));
        });
        return {curve, traveled};
    }

    auto whole() const -> float { return traveled[pieces]; }

    auto until(const float t) const -> float {
        const uint piece = metal::min(uint(t * float(pieces)), pieces - 1U);
        return traveled[piece] + curve.length(float2(place(piece), t));
    }

    auto parameter(const float share) const -> float {
        constexpr float settled = 0x1p-18F;
        const float wanted = share * whole();
        const auto solved = [&] {
            const uint piece = partition_point(0U, pieces - 1U, [&](const uint index) { return traveled[index + 1U] <= wanted; });
            const float inside = safe_div(wanted - traveled[piece], traveled[piece + 1U] - traveled[piece]);
            return fold(
                Steps<6U>(),
                float2((float(piece) + inside) / float(pieces), 1.0F),
                [&](const uint, const float2 held) {
                    const float next = metal::saturate(held.x - safe_div(until(held.x) - wanted, metal::length(curve.velocity(held.x))));
                    return float2(next, metal::abs(next - held.x));
                },
                [](const float2 held) { return held.y > settled; })
                .x;
        };
        return share <= 0.0F ? 0.0F : share >= 1.0F ? 1.0F : solved();
    }
};

// --- [APPROXIMATION]

static inline auto arc_between(const Boundary from, const Boundary to) -> Quadratic_arc {
#pragma METAL fp math_mode(safe)
    constexpr float longest = 4.0F;
    const float2 chord = to.point - from.point;
    const float turn = wedge(from.heading, to.heading);
    const float leaving = wedge(chord, to.heading) / turn;
    const float arriving = wedge(from.heading, chord) / turn;
    const bool meets = leaving > 0.0F && arriving > 0.0F && leaving + arriving < longest * metal::length(chord);
    return {from.point, meets ? from.point + leaving * from.heading : 0.5F * (from.point + to.point), to.point};
}

#endif
