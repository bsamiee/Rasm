#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/image_pair.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/fields/noise.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float hexagon_row = 0.866025404F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Piece {
    float2 center;
    float2 offset = float2(0.0F);
    int4 key = int4(0);
};

struct Front_state {
    float changed;
    float singed;
    float light;
    float bevel;

    static auto at(const shader_front& front, const float4 times, const float footprint) -> Front_state {
        const auto mean = [](const float4 taps) { return metal::dot(taps, float4(1.0F / 4.0F)); };
        const bool4 early = times < 0.0F;
        const float4 rise = ramp(-times, front.ahead);
        const float4 near = 1.0F - metal::select(ramp(times - front.duration, front.behind), rise, early);
        const float width = metal::max(front.duration, footprint);
        const float changed = mean(ramp(times + 0.5F * (width - front.duration), width));
        return {changed, mean(metal::select(float4(1.0F), near * near, early)), mean(near * near), mean(metal::select(float4(0.0F), 1.0F - rise, early))};
    }
};

struct Front_sample {
    Front_state leading;
    Front_state trailing;
    float2 heading;
    float speed;
    float passed;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NOISE]

struct Even_noise {
    float grain;
    float smoothness;
    float step;

    auto operator()(const float2 point, const uint field) const -> float {
        constexpr float octave_deviation = 0.33F;
        const float persistence = 0.5F * (1.0F - smoothness);
        const float octaves = metal::max(-metal::log2(2.0F * grain * step), 0.0F);
        const float deviation = octave_deviation * metal::sqrt((1.0F - persistence) / (1.0F + persistence));
        return normal_survival(fbm(point * grain, {.detail = octaves, .roughness = persistence, .lacunarity = 2.0F}, field, grain * step) / deviation);
    }
};

// --- [OUTLINES]

struct Turn_span {
    float start;
    float reach = math_tau;

    static auto seen(const float2 half_size, const float2 origin, const float angle) -> Turn_span {
        constexpr float margin = 1e-4F;
        const auto beside = [&](const float2 corner) {
            const float2 arm = half_size * corner - origin;
            return metal::all(arm == 0.0F) ? 0.0F : metal::precise::atan2(origin.y * arm.x - origin.x * arm.y, -metal::dot(origin, arm));
        };
        const auto outside = [&] {
            const float4 ends(beside(float2(1.0F, 1.0F)), beside(float2(-1.0F, 1.0F)), beside(float2(1.0F, -1.0F)), beside(float2(-1.0F, -1.0F)));
            const float first = metal::min(metal::min3(ends.x, ends.y, ends.z), ends.w) - margin;
            const float last = metal::max(metal::max3(ends.x, ends.y, ends.z), ends.w) + margin;
            return Turn_span{metal::precise::atan2(-origin.y, -origin.x) + first, last - first};
        };
        return metal::all(metal::abs(origin) < half_size) ? Turn_span{angle} : outside();
    }

    auto operator()(const float2 point) const -> float { return metal::all(point == 0.0F) ? 0.0F : metal::fract((metal::precise::atan2(point.y, point.x) - start) / math_tau) * (math_tau / reach); }
};

struct Outline {
    float corners;
    float inset;
    float angle;

    auto turn(const float2 point) const -> float { return Turn_span{angle}(point); }

    auto operator()(const float2 point) const -> float {
        const auto facing = [&] {
            const float sector = turn(point) * corners;
            const float2 side = bearing(metal::abs(sector - metal::rint(sector)) * math_tau / corners);
            return side.x - (corners > 2.0F ? inset * side.y / metal::tan(M_PI_F / corners) : 0.0F);
        };
        return metal::length(point) * (corners > 0.0F ? facing() : 1.0F);
    }

    auto range(const float2 half_size, const float2 origin) const -> float2 {
        const auto gauge = [&](const float2 corner) { return (*this)(half_size * corner - origin); };
        const float4 ends(gauge(float2(1.0F, 1.0F)), gauge(float2(-1.0F, 1.0F)), gauge(float2(1.0F, -1.0F)), gauge(float2(-1.0F, -1.0F)));
        return float2(metal::min(metal::min3(ends.x, ends.y, ends.z), metal::min(ends.w, 0.0F)), metal::max(metal::max3(ends.x, ends.y, ends.z), ends.w));
    }
};

// --- [FIELD]

struct Forks {
    float nearest;
    metal::float3x2 channels;
};

template <typename Pictures>
struct Order_field {
    const Pictures& pictures;
    shader_order order;
    Outline outline;
    Outline hole;
    Turn_span sweep;
    metal::float2x2 aligned;
    float2 origin;
    float2 range;
    float reach;
    float opening;
    float step;
    uint seed;

    [[gnu::always_inline]] static auto of(const shader_order& order, const uint seed, const Transition_location at, const Pictures& pictures) -> Order_field {
        const float2 half_size = at.half_size();
        const float2 origin = (2.0F * order.center - 1.0F) * half_size;
        const float2 half_piece(1.0F, order.hexagonal != 0U ? 0.5F / hexagon_row : 1.0F);
        const Outline outline{.corners = order.corners, .inset = order.inset, .angle = order.angle};
        const Outline hole{.corners = order.cell_corners, .inset = 0.0F, .angle = order.cell_angle};
        return {
            .pictures = pictures,
            .order = order,
            .outline = outline,
            .hole = hole,
            .sweep = order.winding != 0.0F ? Turn_span::seen(half_size, origin, order.angle) : Turn_span{order.angle},
            .aligned = rotation(-order.angle),
            .origin = origin,
            .range = outline.range(half_size, origin),
            .reach = metal::length(half_size + metal::abs(origin)),
            .opening = order.cell > 0.0F ? hole.range(half_piece, float2(0.0F)).y : 1.0F,
            .step = at.step().y,
            .seed = seed
        };
    }

    auto opened(const float start, const float outward) const -> float { return metal::mix(start, order.growth < 0.0F ? 1.0F - outward : outward, metal::abs(order.growth)); }

    auto outlined(const float2 point) const -> float {
        const float gauge = (outline(point) - range.x) / (range.y - range.x);
        const auto wound = [&] {
            const float arms = order.turns * gauge - metal::copysign(sweep(point), order.winding);
            return metal::mix(gauge, metal::ceil(arms) - arms, metal::abs(order.winding));
        };
        return order.winding != 0.0F ? wound() : gauge;
    }

    auto standing(const float2 point) const -> float {
        const float2 first = metal::cospi(point * order.modes);
        const float2 second = metal::cospi(point * order.modes.yx);
        const float level = first.x * first.y + (order.modes.x == order.modes.y ? 1.0F : -1.0F) * second.x * second.y;
        return 1.0F - metal::sqrt(0.5F * metal::abs(level));
    }

    auto forking(const float2 point) const -> float {
        constexpr uint deepest = 7U;
        const uint field = branch(seed, 1U);
        const float radius = metal::length(point);
        const float turn = outline.turn(point);
        const float trunks = metal::max(metal::rint(order.branches), 1.0F);
        const float levels = metal::clamp(metal::log2(math_tau * reach * order.grain / trunks), 1.0F, float(deepest));
        const float finest = trunks * metal::exp2(levels);
        const auto forked = [&](const uint level) {
            const float share = float(level) / (levels + 1.0F);
            return reach * share * share;
        };
        const auto channel = [&](const float spokes, const float spoke, const uint level) {
            const float around = spoke - spokes * metal::floor(spoke / spokes);
            const float draw = unit_draws(int4(int(around), int(level), 0, 0), field).x;
            const float scale = order.grain * metal::exp2(-0.5F * (levels - float(level)));
            const float sway = order.roughness * gradient_noise(float2(radius * scale, around + 0.5F), branch(field, level)) / scale;
            return float2((spoke + metal::mix(0.5F, draw, order.roughness)) / spokes, sway);
        };
        const auto joined = [&](const uint level, const Forks held) {
            const float spokes = trunks * metal::exp2(float(level));
            const float first = metal::floor(turn * spokes) - 1.0F;
            const float parents = metal::floor(0.5F * turn * spokes) - 1.0F;
            const float parted = level == 0U ? 1.0F : metal::smoothstep(forked(level), forked(level + 1U), radius);
            const auto grown = [&] {
                const metal::float3x2 own(channel(spokes, first, level), channel(spokes, first + 1.0F, level), channel(spokes, first + 2.0F, level));
                const auto apart = [&](const int side) {
                    const int parent = metal::clamp(int(metal::floor(0.5F * (first + float(side))) - parents), 0, 2);
                    const float2 line = metal::mix(held.channels[parent], own[side], parted);
                    return metal::abs((turn - line.x) * math_tau * radius - line.y) * spokes / finest;
                };
                return Forks{metal::min(held.nearest, metal::min3(apart(0), apart(1), apart(2))), own};
            };
            return radius < forked(level) ? held : grown();
        };
        const float distance = fold(Steps<deepest + 1U>(levels + 1.0F), Forks{INFINITY, metal::float3x2(0.0F)}, joined).nearest;
        return opened(radius / reach, metal::sqrt(metal::saturate(finest * distance / (math_tau * metal::max(radius, step)))));
    }

    auto piece(const float2 point) const -> Piece {
        const float2 place = point / order.cell;
        const auto scattered = [&] {
            const auto nearest = Cells<>{{}, order.jitter, 0.0F}(placed(place + 0.5F).branched(branch(seed, 0U))).first;
            return Piece{.center = point + nearest.from * order.cell, .offset = -nearest.from, .key = int4(nearest.cell, 0, 0)};
        };
        const auto regular = [&] {
            const bool hexagonal = order.hexagonal != 0U;
            const float2 row = hexagonal ? float2(0.5F, hexagon_row) : float2(0.0F, 1.0F);
            const float down = place.y / row.y;
            const float2 axial(place.x - row.x * down, down);
            const float2 cell = hexagonal ? hexagon_rounded(axial) : metal::rint(axial);
            const float2 center = float2(cell.x, 0.0F) + row * cell.y;
            return Piece{.center = center * order.cell, .offset = place - center, .key = int4(int2(cell), 0, 0)};
        };
        return order.cell <= 0.0F ? Piece{.center = point} : order.hexagonal != 0U || order.jitter <= 0.0F ? regular() : scattered();
    }

    auto guided(const float shape, const float2 uv) const -> float {
        const float level = metal::saturate(order.influence > 0.0F ? metal::mix(shape, pictures.coverage(order.coverage, metal::saturate(uv)), order.influence) : shape);
        const auto repeated = [&] {
            const float last = metal::ceil(order.repeats) - 1.0F;
            const float course = level * order.repeats;
            const float place = metal::min(metal::floor(course), last);
            return metal::mix(course - place, place / last, order.stagger);
        };
        return order.repeats > 1.0F ? repeated() : level;
    }

    auto operator()(const Transition_location at) const -> float {
        const Piece held = piece(at.point());
        const float2 point = held.center - origin;
        const auto run = [&](const float shape) { return guided(shape, at.frame_uv(held.center)); };
        const auto roughened = [&] {
            const float plain = run(metal::any(order.modes > 0.0F) ? standing(aligned * point) : outlined(point));
            const float2 grained = aligned * held.center / float2(metal::max(order.stretch, 1.0F), 1.0F);
            const Even_noise noise{.grain = order.grain, .smoothness = order.smoothness, .step = step};
            return order.roughness > 0.0F ? metal::mix(plain, noise(grained, branch(seed, 2U)), order.roughness) : plain;
        };
        const float rough = order.branches > 0.0F ? run(forking(point)) : roughened();
        const auto drawn = [&] { return order.cell > 0.0F ? unit_draws(held.key, branch(seed, 3U)).x : sample_sequence(uint2(at.uv * at.extent / at.pixel), 0U, branch(seed, 3U))(0U).square.x; };
        const float strewn = order.scatter > 0.0F ? metal::mix(rough, drawn(), order.scatter) : rough;
        const float arrival = order.growth != 0.0F && order.cell > 0.0F ? opened(strewn, metal::saturate(hole(2.0F * held.offset) / opening)) : strewn;
        return order.inverted != 0U ? 1.0F - arrival : arrival;
    }
};

// --- [FRONTS]

struct Fronts {
    float4 orders;
    float2 slope;
    float footprint;
    float start;
    float whole;
    float hold;

    template <typename Pictures>
    static auto measured(const shader_order_transition& transition, const Transition_location at, const Pictures& pictures) -> Fronts {
        constexpr metal::array<float2, 4> taps{{float2(-0.125F, -0.375F), float2(0.375F, -0.125F), float2(-0.375F, 0.125F), float2(0.125F, 0.375F)}};
        constexpr float tap_moment = 0.3125F;
        constexpr float gaps_over_kept = 3.0F / 2.0F;
        const shader_front& leading = transition.leading;
        const shader_front& trailing = transition.trailing;
        const float start = metal::max(leading.ahead, trailing.ahead - trailing.lag);
        const float whole = start + metal::max(leading.duration + leading.behind, trailing.lag + trailing.duration + trailing.behind);
        const float hold = metal::max(1.0F - whole, 0.0F);
        const auto drawn = [&] {
            const auto field = Order_field<Pictures>::of(transition.order, transition.frame.seed, at, pictures);
            return fold(Steps<4U>(), float4(0.0F), [&](const uint tap, const float4 held) { return metal::select(held, float4(field(at.beside(taps[tap]))), uint4(0U, 1U, 2U, 3U) == tap); });
        };
        const float4 orders = hold > 0.0F ? drawn() : float4(0.0F);
        const float4 low = metal::min(orders, orders.yxwz);
        const float4 high = metal::max(orders, orders.yxwz);
        const float2 inner(metal::max(low.x, low.z), metal::min(high.x, high.z));
        const float2 middle(metal::min(inner.x, inner.y), metal::max(inner.x, inner.y));
        const float3 gaps(middle.x - metal::min(low.x, low.z), middle.y - middle.x, metal::max(high.x, high.z) - middle.y);
        return {
            .orders = orders,
            .slope = (orders.x * taps[0] + orders.y * taps[1] + orders.z * taps[2] + orders.w * taps[3]) / tap_moment,
            .footprint = gaps_over_kept * hold * (gaps.x + gaps.y + gaps.z - metal::max3(gaps.x, gaps.y, gaps.z)),
            .start = start,
            .whole = whole,
            .hold = hold
        };
    }

    auto operator()(const shader_order_transition& transition, const Transition_location at) const -> Front_sample {
        const float4 times = at.progress * metal::max(whole, 1.0F) - orders * hold - start;
        const float4 later = times - transition.trailing.lag;
        return {
            Front_state::at(transition.leading, times, footprint),
            Front_state::at(transition.trailing, later, footprint),
            safe_normalize(slope),
            hold * metal::length(slope) * at.side() / at.pixel.y,
            metal::dot(later, float4(1.0F / 4.0F))
        };
    }
};

// --- [FLOWS]

template <typename Pictures>
static inline auto travel_of(const shader_flow& flow, const uint seed, const Transition_location at, const float2 heading, const Pictures& pictures) -> float2 {
    const auto streaked = [&] {
        const float2 along = metal::normalize(flow.drift);
        const float streak = metal::floor(metal::dot(at.point(), float2(-along.y, along.x)) * flow.streaks);
        return flow.drift * metal::mix(1.0F, unit_draws(int4(int(streak), 0, 0, 0), branch(seed, 4U)).x, flow.unevenness);
    };
    const auto stirred = [&] {
        const float2 place = at.point() * flow.eddies;
        return metal::clamp(float2(gradient_noise(place, branch(seed, 5U)), gradient_noise(place, branch(seed, 6U))), -1.0F, 1.0F);
    };
    const auto graded = [&] {
        const auto level = [&](const float2 offset) {
            const float2 place = at.uv + offset / at.extent;
            return straight_luma(0.5F * (pictures.first(place) + pictures.second(place)));
        };
        return metal::clamp(central_difference(level, float2(0.0F), flow.gradient_width), -1.0F, 1.0F);
    };
    const float2 swayed = rotation(flow.angle)
                          * ((flow.turbulence > 0.0F ? flow.turbulence * stirred() : float2(0.0F)) + (flow.gradient > 0.0F ? flow.gradient * graded() : float2(0.0F))
                              + (flow.sampled > 0.0F ? flow.sampled * metal::clamp(pictures.map(at.uv).xy, -1.0F, 1.0F) : float2(0.0F)));
    return (metal::any(flow.drift != 0.0F) ? streaked() : float2(0.0F)) - flow.advance * heading + swayed * clearance(at.uv, swayed / at.extent);
}

static inline auto flowed(const shader_flow& flow, const Transition_location at, const float2 travel, const float time) -> float2 {
    const auto swirled = [&] {
        const float2 arm = at.from(flow.center);
        const float share = metal::saturate(1.0F - safe_div(metal::length(arm), flow.radius, 1.0F));
        return flow.center + rotation(time * flow.turn * coverage_falloff(share, flow.falloff)) * arm * at.side() / at.extent;
    };
    return (flow.turn != 0.0F ? swirled() : at.uv) + travel * time / at.extent;
}

// --- [TRANSITION]

template <typename Pictures>
struct Ordered {
    const shader_order_transition& transition;
    const Pictures& pictures;
    Fronts fronts;
    float2 travel;
    float2 noise;

    static auto of(const shader_order_transition& transition, const Transition_location at, const Pictures& pictures) -> Ordered {
        const Fronts fronts = Fronts::measured(transition, at, pictures);
        const auto grained = [&](const shader_front& side, const uint stream) {
            return side.breakup > 0.0F ? Even_noise{.grain = side.grain, .smoothness = 0.0F, .step = at.step().y}(at.point(), branch(transition.frame.seed, stream)) : 1.0F;
        };
        return {
            transition,
            pictures,
            fronts,
            travel_of(transition.flow, transition.frame.seed, at, safe_normalize(fronts.slope), pictures),
            float2(grained(transition.leading, 7U), grained(transition.trailing, 8U))
        };
    }

    auto operator()(const Transition_location at) const -> float4 {
        const shader_front& leading = transition.leading;
        const shader_front& trailing = transition.trailing;
        const shader_transition_light& light = transition.light;
        const Front_sample front = fronts(transition, at);
        const auto marked = [&](const shader_front& side, const Front_state state, const float amount, const float grained, const float4 color) {
            const float3 stained = color.rgb * metal::mix(float3(1.0F), side.stain.rgb, side.stain.a * amount) * (1.0F - state.light * side.emission.a);
            return float4(stained + side.emission.rgb * (state.light * color.a * metal::mix(1.0F, 2.0F * grained * grained, side.breakup)), color.a);
        };
        const auto refracted = [&](const auto picture, const float time, const float bend) {
            const float2 place = flowed(transition.flow, at, travel, time);
            const float4 color = picture(place + front.heading * bend / at.extent);
            return bend != 0.0F ? color * metal::min(1.0F, safe_div(picture(place).a, color.a)) : color;
        };
        const bool relieved = trailing.relief > 0.0F;
        const auto raised = [&](const float4 color) {
            const float slope = trailing.relief * front.speed / trailing.ahead;
            const float fall = front.trailing.bevel;
            const float3 normal = metal::normalize(float3(-front.heading * (slope * fall), metal::sqrt(metal::saturate(1.0F - fall * fall)) + FLT_EPSILON));
            return lit(light, color, normal, float3(0.0F, 0.0F, 1.0F), 1.0F, 1.0F);
        };
        const auto shaded = [&](const float4 color) {
            const float reach = trailing.relief * metal::max(metal::dot(light.direction.xy, front.heading) / light.direction.z, 0.0F);
            const float penumbra = trailing.relief * (light.direction.w + light.ambient) + at.step().y;
            return dimmed(color, light.shadow * metal::saturate(0.5F + (reach - safe_div(front.passed, front.speed, INFINITY)) / penumbra));
        };
        const float share = front.trailing.changed;
        const auto held = [&] {
            const float singed = metal::max(front.leading.singed, front.leading.changed);
            const float4 color = marked(leading, front.leading, singed, noise.x, refracted(pictures.first, share, front.leading.light * leading.refraction));
            return relieved && front.trailing.bevel > 0.0F ? raised(color) : color;
        };
        const auto opened = [&] {
            const float4 color = refracted(pictures.second, share - 1.0F, front.trailing.light * trailing.refraction);
            return relieved ? shaded(color) : color;
        };
        return marked(trailing, front.trailing, front.trailing.light, noise.y, shading::mixed(share, held, opened));
    }
};

template <typename Pictures>
[[gnu::always_inline]] inline auto shader_order_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    return Ordered<Pictures>::of(*this, at, pictures)(at);
}

template <typename Shots, typename Pictures>
[[gnu::always_inline]] inline auto shader_order_transition::exposed(const Shots shots, const Pictures pictures) const -> metal::float2x4 {
    return shots.gathered(Ordered<Pictures>::of(*this, shots.at, pictures));
}

#endif
