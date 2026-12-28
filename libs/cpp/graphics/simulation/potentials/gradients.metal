#include "gradients.h"
#include "graphics/shading/kernel.h"
#include "graphics/simulation/domain.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Border {
    float drain;
    float asked;
    bool open;
};

struct Masked {
    simulation_potential_channel step;
    metal::texture2d<float, metal::access::read> mask;

    auto placed(const int2 cell) const -> int2 {
        const int2 size(int(step.width), int(step.height));
        return step.problem.edge == simulation_side_periodic ? (cell + size) % size : cell;
    }

    auto holds(const int2 cell) const -> bool { return metal::all(cell >= 0 && cell < int2(int(step.width), int(step.height))); }

    auto covered(const int2 cell) const -> float { return metal::is_null_texture(mask) ? 1.0F : metal::saturate(mask.read(uint2(cell)).r); }

    auto solved(const int2 cell) const -> bool {
        constexpr float least = 0x1p-6F;
        return holds(cell) && covered(cell) >= least;
    }

    auto channel(const metal::texture2d<float, metal::access::read> picture, const int2 cell) const -> float {
        return metal::is_null_texture(picture) ? 0.0F : picture.read(uint2(cell))[step.channel];
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void simulation_potential_prepare(metal::texture2d<float, metal::access::write> wanted [[texture(0)]],
    metal::texture2d<float, metal::access::write> faces [[texture(1)]],
    metal::texture2d<float, metal::access::write> drains [[texture(2)]],
    metal::texture2d<float, metal::access::write> solution [[texture(3)]],
    const metal::texture2d<float, metal::access::read> source [[texture(4)]],
    const metal::texture2d<float, metal::access::read> slopes [[texture(5)]],
    const metal::texture2d<float, metal::access::read> guide [[texture(6)]],
    const metal::texture2d<float, metal::access::read> mask [[texture(7)]],
    const metal::texture2d<float, metal::access::read> held [[texture(8)]],
    constant simulation_potential_channel& step [[buffer(0)]]) {
    constexpr float neighbors = 4.0F;
    constexpr float half_cell = 2.0F;
    const simulation_potential_problem problem = step.problem;
    const Masked masked{step, mask};
    const uint2 at = grid_position();
    const int2 cell = int2(at);
    const float curvature = 1.0F / (problem.pitch * problem.pitch);
    const auto beside = [&](const uint axis, const int way) {
        const int2 next = masked.placed(cell + way * axis_unit(axis).xy);
        const auto across = [&] {
            const float slope = metal::is_null_texture(slopes) ? 0.0F : 0.5F * float(way) * (slopes.read(at)[axis] + slopes.read(uint2(next))[axis]);
            const float rise = (slope + (masked.channel(guide, next) - masked.channel(guide, cell)) / problem.pitch) / problem.pitch;
            const bool open = masked.solved(next);
            const float drain = open ? 0.0F : curvature;
            return Border{drain, rise - (open ? 0.0F : drain * masked.channel(held, next)), open};
        };
        const float drain = problem.edge == simulation_side_open ? half_cell * curvature : 0.0F;
        return masked.holds(next) ? across() : Border{drain, -drain * masked.channel(held, cell), false};
    };
    const auto prepared = [&] {
        const Border left = beside(0U, -1);
        const Border right = beside(0U, 1);
        const Border above = beside(1U, -1);
        const Border below = beside(1U, 1);
        const float covered = masked.covered(cell);
        const float drain = curvature * neighbors * (1.0F - covered) / covered + problem.screening;
        const float asked = problem.load[step.channel] + masked.channel(source, cell) - drain * masked.channel(held, cell);
        return float4(asked + left.asked + right.asked + above.asked + below.asked, drain + left.drain + right.drain + above.drain + below.drain, float(left.open), float(above.open));
    };
    const bool solved = masked.solved(cell);
    const float4 state = solved ? prepared() : float4(0.0F);
    wanted.write(float4(state.x), at);
    drains.write(float4(state.y), at);
    faces.write(float4(state.zw, float(solved), 1.0F), at);
    solution.write(float4(0.0F), at);
}

[[kernel]] void simulation_potential_compose(metal::texture2d<float, metal::access::write> result [[texture(0)]],
    const metal::array<metal::texture2d<float, metal::access::read>, 4> channels [[texture(1)]],
    const metal::texture2d<float, metal::access::read> mask [[texture(5)]],
    const metal::texture2d<float, metal::access::read> held [[texture(6)]],
    constant simulation_potential_channel& step [[buffer(0)]]) {
    const uint2 at = grid_position();
    const auto found = [&](const uint channel, const float absent) { return metal::is_null_texture(channels[channel]) ? absent : channels[channel].read(at).r; };
    const auto kept = [&] { return metal::is_null_texture(held) ? float4(0.0F) : held.read(at); };
    result.write(Masked{step, mask}.solved(int2(at)) ? float4(found(0U, 0.0F), found(1U, 0.0F), found(2U, 0.0F), found(3U, 1.0F)) : kept(), at);
}
