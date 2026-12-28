#include <metal_stdlib>

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "paper.h"
#include "processes.h"
#include "tearing.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Line_place {
    float2 point;
    float2 heading;
};

struct Drawn_line {
    const device packed_float2* points;
    uint edges;

    auto edge(const uint index) const -> metal::float2x2 { return metal::float2x2(float2(points[index]), float2(points[index + 1U]) - float2(points[index])); }

    auto measured() const -> float2 {
        return fold(Steps<tearing_limit_points>(edges), float2(0.0F), [&](const uint index, const float2 held) {
            const metal::float2x2 along = edge(index);
            return held + float2(metal::length(along[1]), wedge(along[0], along[0] + along[1]));
        });
    }

    auto at(const float walked) const -> Line_place {
        struct Reached {
            float passed;
            Line_place place;
        };

        return fold(Steps<tearing_limit_points>(edges), Reached{0.0F, {float2(points[0]), float2(1.0F, 0.0F)}}, [&](const uint index, const Reached held) {
            const metal::float2x2 along = edge(index);
            const float span = metal::length(along[1]);
            const float inside = walked - held.passed;
            return Reached{held.passed + span, inside >= 0.0F && span > 0.0F ? Line_place{along[0] + along[1] * metal::saturate(inside / span), along[1] / span} : held.place};
        }).place;
    }
};

struct Rip_tip {
    float2 point;
    float walked;
    bool stopped;
    float2 low;
    float2 high;
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_rip_paths(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device Print_process& process [[buffer(0)]], const device Paper_sheet& sheet [[buffer(2)]]) {
    constexpr float ahead = 6.0F;
    constexpr float closing = 16.0F;
    const uint row = grid_position().y;
    const Paper_rows rows{&sheet};
    const Paper_rip rip = rows.rips()[row];
    const float2 grain = bearing(process.stock.grain);
    const float tooth = process.stock.tooth_size;
    const uint field = branch(seeded(sheet.seed), 32U + row);
    const Drawn_line line{rows.points() + rip.first, metal::max(rip.count, 1U) - 1U};
    const float2 measure = line.measured();
    const float stride = measure.x / float(rip_table_steps - 1U);
    const float2 first(line.points[0]);
    const bool closed = metal::distance(first, float2(line.points[line.edges])) <= 0.02F * measure.x;

    const auto fastened_at = [&](const float2 point) {
        return fold(Steps<tearing_limit_fasteners>(sheet.fastener_count), false, [&](const uint index, const bool held) {
            const Paper_fastener fastener = rows.fasteners()[index];
            return held || fastener_distance(fastener, point) < 0.0F;
        });
    };
    const auto stepped = [&](const uint index, const Rip_tip tip) {
        const float walked = stride * float(index + 1U);
        const Line_place drawn = line.at(walked);
        const float2 pull = drawn.point + ahead * stride * drawn.heading - tip.point;
        const float2 aim = safe_normalize(pull);
        const float2 fiber = metal::dot(aim, grain) < 0.0F ? -grain : grain;
        const float flocs = gradient_noise(tip.point / rip.straying, branch(field, 0U)) / noise_deviation;
        const float strands = gradient_noise(tip.point / metal::max(4.0F * tooth, stride), branch(field, 1U)) / noise_deviation;
        const float strayed = metal::saturate(metal::distance(tip.point, drawn.point) / rip.straying);
        const float caught = metal::saturate(rip.following * (1.0F + 0.5F * flocs) * (1.0F - strayed * strayed));
        const float2 heading = safe_normalize(metal::mix(aim, fiber, caught) + 0.35F * strands * float2(-aim.y, aim.x));
        const float pace = metal::clamp(metal::length(pull) / (ahead * stride), 0.5F, 2.0F);
        const float2 moved = tip.point + stride * pace * heading;
        const float eased = closed ? metal::saturate(float(rip_table_steps - 2U - index) / closing) : 1.0F;
        const float2 next = metal::mix(drawn.point, moved, eased);
        const bool stopped = tip.stopped || (rip.action == rip_action_opened && fastened_at(next));
        const float2 point = stopped ? tip.point : next;
        const float length = stopped ? tip.walked : walked;
        const float2 low = metal::min(tip.low, point);
        const float2 high = metal::max(tip.high, point);
        const uint place = index + 1U;
        output.write(float4(point, length, 0.0F), uint2(place, row));

        const bool last = place + 1U == rip_table_steps;
        const bool turned = place % rip_table_run == 0U;
        turned || last ? output.write(float4(0.5F * (low + high), 0.5F * metal::distance(low, high), 0.0F), uint2(rip_table_steps + (place - 1U) / rip_table_run, row)) : void();
        return Rip_tip{point, length, stopped, turned ? point : low, turned ? point : high};
    };
    output.write(float4(first, 0.0F, 0.0F), uint2(0U, row));
    const Rip_tip end = fold(Steps<rip_table_steps - 1U>(), Rip_tip{first, 0.0F, false, first, first}, stepped);
    output.write(
        float4(end.walked, closed ? metal::copysign(1.0F, measure.y) : -1.0F, float(least(edge_depths(float2(sheet.size), first)) > rip.straying), 0.0F), uint2(rip_table_steps + rip_table_runs, row));
}
