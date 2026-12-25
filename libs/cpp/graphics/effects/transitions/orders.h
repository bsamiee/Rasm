#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/image_pair.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/voronoi.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float hexagon_row = 0.866025404F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Piece {
    float2 center;
    float2 offset;
    int4 key;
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

static inline auto even_noise(const float2 point, const float grain, const float smoothness, const float step, const uint field) -> float {
    constexpr float octave_deviation = 0.33F;
    const float persistence = 0.5F * (1.0F - smoothness);
    const float octaves = metal::max(-metal::log2(2.0F * grain * step), 0.0F);
    const float deviation = octave_deviation * metal::sqrt((1.0F - persistence) / (1.0F + persistence));
    return normal_survival(fbm(point * grain, {octaves, persistence, 2.0F}, field, grain * step) / deviation);
}

// --- [OUTLINES]

static inline auto turn_of(const float2 point, const float start) -> float { return metal::all(point == 0.0F) ? 0.0F : metal::fract((metal::precise::atan2(point.y, point.x) - start) / math_tau); }

static inline auto outline_gauge(const float2 point, const float corners, const float inset, const float angle) -> float {
    const auto facing = [&] {
        const float sector = turn_of(point, angle) * corners;
        const float2 side = bearing(metal::abs(sector - metal::rint(sector)) * math_tau / corners);
        return side.x - (corners > 2.0F ? inset * side.y / metal::tan(M_PI_F / corners) : 0.0F);
    };
    return metal::length(point) * (corners > 0.0F ? facing() : 1.0F);
}

static inline auto outline_range(const float2 half_size, const float2 origin, const float corners, const float inset, const float angle) -> float2 {
    const auto gauge = [&](const float across, const float down) { return outline_gauge(half_size * float2(across, down) - origin, corners, inset, angle); };
    const float4 ends(gauge(1.0F, 1.0F), gauge(-1.0F, 1.0F), gauge(1.0F, -1.0F), gauge(-1.0F, -1.0F));
    return float2(metal::min(metal::min3(ends.x, ends.y, ends.z), metal::min(ends.w, 0.0F)), metal::max(metal::max3(ends.x, ends.y, ends.z), ends.w));
}

static inline auto wound(const float gauge, const float turn, const float winding) -> float {
    const float share = metal::abs(winding);
    const float closing = (1.0F - share) * gauge;
    const float turns = closing / share - metal::copysign(turn, winding);
    return share > 0.0F ? closing + share * (metal::ceil(turns) - turns) : gauge;
}

static inline auto opened_order(const float start, const float outward, const float growth) -> float { return metal::mix(start, growth < 0.0F ? 1.0F - outward : outward, metal::abs(growth)); }

static inline auto standing_order(const float2 point, const float2 modes) -> float {
    const float2 first = metal::cospi(point * modes);
    const float2 second = metal::cospi(point * modes.yx);
    const float level = first.x * first.y + (modes.x == modes.y ? 1.0F : -1.0F) * second.x * second.y;
    return 1.0F - metal::sqrt(0.5F * metal::abs(level));
}

static inline auto branching_order(const float2 point, const shader_order& order, const float reach, const float step, const uint field) -> float {
    constexpr uint deepest = 7U;
    const float radius = metal::length(point);
    const float turn = turn_of(point, order.angle);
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
    const auto joined = [&](const uint level, const float nearest) {
        const float spokes = trunks * metal::exp2(float(level));
        const float parted = level == 0U ? 1.0F : metal::smoothstep(forked(level), forked(level + 1U), radius);
        const auto apart = [&](const float side) {
            const float spoke = metal::floor(turn * spokes) + side;
            const float2 own = channel(spokes, spoke, level);
            const float2 line = parted < 1.0F ? metal::mix(channel(0.5F * spokes, metal::floor(0.5F * spoke), level - 1U), own, parted) : own;
            return metal::abs((turn - line.x) * math_tau * radius - line.y) * spokes / finest;
        };
        return radius < forked(level) ? nearest : metal::min(nearest, metal::min3(apart(-1.0F), apart(0.0F), apart(1.0F)));
    };
    const float distance = fold(Steps<deepest + 1U>(levels + 1.0F), INFINITY, joined);
    return opened_order(radius / reach, metal::sqrt(metal::saturate(finest * distance / (math_tau * metal::max(radius, step)))), order.growth);
}

// --- [PIECES]

static inline auto piece_of(const shader_order& order, const float2 point, const uint field) -> Piece {
    const float2 place = point / order.cell;
    const auto scattered = [&] {
        const Cell_lattice lattice{place, order.jitter, field};
        const Voronoi_site site = voronoi_nearest(lattice, 2.0F);
        const float2 offset = (lattice.point.local - site.site).xy;
        return Piece{point - offset * order.cell, offset, site.cell};
    };
    const auto regular = [&] {
        const bool hexagonal = order.hexagonal != 0U;
        const float2 row = hexagonal ? float2(0.5F, hexagon_row) : float2(0.0F, 1.0F);
        const float down = place.y / row.y;
        const float2 axial(place.x - row.x * down, down);
        const float2 cell = hexagonal ? hexagon_rounded(axial) : metal::rint(axial);
        const float2 center = float2(cell.x, 0.0F) + row * cell.y;
        return Piece{center * order.cell, place - center, int4(int2(cell), 0, 0)};
    };
    return order.cell <= 0.0F ? Piece{point, float2(0.0F), int4(0)} : order.hexagonal != 0U || order.jitter <= 0.0F ? regular() : scattered();
}

// --- [FIELD]

template <typename Pictures>
struct Order_field {
    const Pictures& pictures;
    metal::float2x2 aligned;
    float2 origin;
    float2 range;
    float reach;
    float hole;
    float step;
    uint seed;

    static auto of(const shader_order& order, const uint seed, const Transition_location at, const Pictures& pictures) -> Order_field {
        const float2 half_size = at.half_size();
        const float2 origin = (2.0F * order.center - 1.0F) * half_size;
        const float2 half_piece(1.0F, order.hexagonal != 0U ? 0.5F / hexagon_row : 1.0F);
        return {pictures,
            rotation(-order.angle),
            origin,
            outline_range(half_size, origin, order.corners, order.inset, order.angle),
            metal::length(half_size + metal::abs(origin)),
            order.cell > 0.0F ? outline_range(half_piece, float2(0.0F), order.cell_corners, 0.0F, order.cell_angle).y : 1.0F,
            at.step().y,
            seed};
    }

    auto operator()(const shader_order& order, const Transition_location at) const -> float {
        const Piece piece = piece_of(order, at.point(), branch(seed, 0U));
        const float2 point = piece.center - origin;
        const auto outlined = [&] {
            const float gauge = (outline_gauge(point, order.corners, order.inset, order.angle) - range.x) / (range.y - range.x);
            return wound(gauge, order.winding != 0.0F ? turn_of(point, order.angle) : 0.0F, order.winding);
        };
        const float shape = order.branches > 0.0F            ? branching_order(point, order, reach, step, branch(seed, 1U))
                            : metal::any(order.modes > 0.0F) ? standing_order(aligned * point, order.modes)
                                                             : outlined();
        const float guided = metal::saturate(order.influence > 0.0F ? metal::mix(shape, pictures.coverage(order.coverage, metal::saturate(at.frame_uv(piece.center))), order.influence) : shape);
        const float plain = order.repeats > 1.0F ? metal::fract(guided * order.repeats) : guided;
        const float2 grained = aligned * piece.center / float2(metal::max(order.stretch, 1.0F), 1.0F);
        const float rough = order.roughness > 0.0F && order.branches <= 0.0F ? metal::mix(plain, even_noise(grained, order.grain, order.smoothness, step, branch(seed, 2U)), order.roughness) : plain;
        const auto drawn = [&] { return order.cell > 0.0F ? unit_draws(piece.key, branch(seed, 3U)).x : sample_sequence(uint2(at.uv * at.extent / at.pixel), 0U, branch(seed, 3U))(0U).square.x; };
        const float strewn = order.scatter > 0.0F ? metal::mix(rough, drawn(), order.scatter) : rough;
        const auto opened = [&] { return opened_order(strewn, metal::saturate(outline_gauge(2.0F * piece.offset, order.cell_corners, 0.0F, order.cell_angle) / hole), order.growth); };
        const float arrival = order.growth != 0.0F && order.cell > 0.0F ? opened() : strewn;
        return order.inverted != 0U ? 1.0F - arrival : arrival;
    }
};

// --- [FRONTS]

template <typename Pictures>
static inline auto fronted(const shader_order_transition& transition, const Transition_location at, const Pictures& pictures) -> Front_sample {
    constexpr metal::array<float2, 4> taps{{float2(-0.125F, -0.375F), float2(0.375F, -0.125F), float2(-0.375F, 0.125F), float2(0.125F, 0.375F)}};
    constexpr float tap_moment = 0.3125F;
    const shader_front& leading = transition.leading;
    const shader_front& trailing = transition.trailing;
    const float start = metal::max(leading.ahead, trailing.ahead - trailing.lag);
    const float whole = start + metal::max(leading.duration + leading.behind, trailing.lag + trailing.duration + trailing.behind);
    const float hold = metal::max(1.0F - whole, 0.0F);
    const auto measured = [&] {
        const auto field = Order_field<Pictures>::of(transition.order, transition.frame.seed, at, pictures);
        return fold(Steps<4U>(), float4(0.0F), [&](const uint tap, const float4 held) {
            return metal::select(held, float4(field(transition.order, at.beside(taps[tap]))), uint4(0U, 1U, 2U, 3U) == tap);
        });
    };
    const float4 orders = hold > 0.0F ? measured() : float4(0.0F);
    const float2 slope = (orders.x * taps[0] + orders.y * taps[1] + orders.z * taps[2] + orders.w * taps[3]) / tap_moment;
    const float4 low = metal::min(orders, orders.yxwz);
    const float4 high = metal::max(orders, orders.yxwz);
    const float2 inner(metal::max(low.x, low.z), metal::min(high.x, high.z));
    const float2 middle(metal::min(inner.x, inner.y), metal::max(inner.x, inner.y));
    const float3 gaps(middle.x - metal::min(low.x, low.z), middle.y - middle.x, metal::max(high.x, high.z) - middle.y);
    const float footprint = 1.5F * hold * (gaps.x + gaps.y + gaps.z - metal::max3(gaps.x, gaps.y, gaps.z));
    const float4 times = at.progress * metal::max(whole, 1.0F) - orders * hold - start;
    const float4 later = times - trailing.lag;
    return {Front_state::at(leading, times, footprint), Front_state::at(trailing, later, footprint), safe_normalize(slope), hold * metal::length(slope) * at.side() / at.pixel.y, metal::dot(later, float4(1.0F / 4.0F))};
}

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
inline auto shader_order_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    const Front_sample front = fronted(*this, at, pictures);
    const auto marked = [&](const shader_front& side, const Front_state state, const float amount, const uint stream, const float4 color) {
        const float noise = side.breakup > 0.0F ? even_noise(at.point(), side.grain, 0.0F, at.step().y, branch(frame.seed, stream)) : 1.0F;
        const float3 stained = color.rgb * metal::mix(float3(1.0F), side.stain.rgb, side.stain.a * amount) * (1.0F - state.light * side.emission.a);
        return float4(stained + side.emission.rgb * (state.light * color.a * metal::mix(1.0F, 2.0F * noise * noise, side.breakup)), color.a);
    };
    const float2 travel = travel_of(flow, frame.seed, at, front.heading, pictures);
    const auto moved = [&](const float time, const float bend) { return flowed(flow, at, travel, time) + front.heading * bend / at.extent; };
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
        const float4 color = marked(leading, front.leading, metal::max(front.leading.singed, front.leading.changed), 7U, pictures.first(moved(share, front.leading.light * leading.refraction)));
        return relieved && front.trailing.bevel > 0.0F ? raised(color) : color;
    };
    const auto opened = [&] {
        const float4 color = pictures.second(moved(share - 1.0F, front.trailing.light * trailing.refraction));
        return relieved ? shaded(color) : color;
    };
    return marked(trailing, front.trailing, front.trailing.light, 8U, shading::mixed(share, held, opened));
}

#endif
