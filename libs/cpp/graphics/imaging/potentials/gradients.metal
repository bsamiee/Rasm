#include <metal_stdlib>

#include "gradients.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/grid.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Block_rise {
    float2 within;
    float2 onward;
    float twist;

    static auto of(const metal::texture2d<float, metal::access::read> rises, const int2 block) -> Block_rise {
        const auto [corner, right] = clamped_pair<2, 1>(rises, 2 * block);
        const auto [below, opposite] = clamped_pair<2, 1>(rises, 2 * block, int2(0, 1));
        const float2 paired = float2(2 * block + 1 < int2(texture_extent(rises)));
        const float2 far(below.x, right.y);
        return {0.5F * paired * (corner.xy + far), 0.5F * (opposite.xy + float2(right.x, below.y)), 0.5F * paired.x * paired.y * metal::dot(far - corner.xy, float2(1.0F))};
    }
};

struct Border {
    float drain;
    float asked;
    float share;
};

struct Pixels {
    imaging_poisson_channel step;

    auto size() const -> int2 { return int2(int(step.width), int(step.height)); }

    auto joined() const -> bool2 { return bool2(step.problem.across == imaging_poisson_edge_joined, step.problem.down == imaging_poisson_edge_joined); }

    auto placed(const int2 cell) const -> int2 { return metal::select(cell, (cell + size()) % size(), joined()); }

    auto holds(const int2 cell) const -> bool { return metal::all(cell >= 0 && cell < size()); }

    auto channel(const metal::texture2d<float, metal::access::read> picture, const int2 cell) const -> float { return read_or(picture, uint2(cell), float4(0.0F))[step.channel]; }
};

struct Masked {
    Pixels pixels;
    metal::texture2d<float, metal::access::read> mask;

    auto covered(const int2 cell) const -> float { return metal::saturate(read_or(mask, uint2(cell), float4(1.0F)).r); }

    auto solved(const int2 cell) const -> bool {
        constexpr float least = 0x1p-6F;
        return pixels.holds(cell) && covered(cell) >= least;
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [START]

[[kernel]] void imaging_poisson_rises(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> slopes [[texture(1)]],
    metal::texture2d<float, metal::access::read> finer [[texture(2)]],
    constant imaging_poisson_channel& step [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const auto stated = [&] {
        const Pixels pixels{step};
        const auto slope = [&](const int2 offset) { return slopes.read(uint2(metal::min(pixels.placed(int2(pixel) + offset), pixels.size() - 1))).xy; };
        return 0.5F * float2(step.problem.pitch) * (slope(int2(0)) + float2(slope(int2(1, 0)).x, slope(int2(0, 1)).y));
    };
    const auto reduced = [&] {
        const auto block = [&](const uint2 onward) { return Block_rise::of(finer, int2((pixel + onward) % texture_extent(output))); };
        const Block_rise own = block(uint2(0U));
        return own.onward + 0.5F * (own.within + float2(block(uint2(1U, 0U)).within.x, block(uint2(0U, 1U)).within.y));
    };
    output.write(float4(metal::is_null_texture(slopes) ? reduced() : stated(), 0.0F, 1.0F), pixel);
}

[[kernel]] void imaging_poisson_raised(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> rises [[texture(1)]],
    metal::texture2d<float, metal::access::read> coarse [[texture(2)]]) {
    const uint2 pixel = grid_position();
    const Block_rise block = Block_rise::of(rises, int2(pixel / 2U));
    const float2 side = float2(pixel % 2U) - 0.5F;
    const float mean = read_or(coarse, pixel / 2U, float4(0.0F)).r;
    output.write(float4(mean + metal::dot(side, block.within) + side.x * side.y * block.twist, 0.0F, 0.0F, 1.0F), pixel);
}

// --- [EQUATION]

[[kernel]] void imaging_poisson_prepare(metal::texture2d<float, metal::access::write> wanted [[texture(0)]],
    metal::texture2d<float, metal::access::write> faces [[texture(1)]],
    metal::texture2d<float, metal::access::write> drains [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    metal::texture2d<float, metal::access::read> slopes [[texture(4)]],
    metal::texture2d<float, metal::access::read> guide [[texture(5)]],
    metal::texture2d<float, metal::access::read> mask [[texture(6)]],
    metal::texture2d<float, metal::access::read> held [[texture(7)]],
    metal::texture2d<float, metal::access::read> joints [[texture(8)]],
    metal::texture2d<float, metal::access::read> start [[texture(9)]],
    constant imaging_poisson_channel& step [[buffer(0)]]) {
    constexpr float half_cell = 2.0F;
    const imaging_poisson_problem problem = step.problem;
    const Pixels pixels{step};
    const Masked masked{pixels, mask};
    const uint2 at = grid_position();
    const int2 cell = int2(at);
    const float2 pitch(problem.pitch);
    const float2 curvature = 1.0F / (pitch * pitch);
    const auto begun = [&](const int2 place) { return read_or(start, uint2(place), float4(0.0F)).r; };
    const auto joint = [&](const int2 place, const uint axis) { return read_or(joints, uint2(place), float4(1.0F))[axis]; };

    // --- [BORDERS]

    const auto prepared = [&] {
        const float2 own_slope = read_or(slopes, at, float4(0.0F)).xy;
        const float2 own_joint = read_or(joints, at, float4(1.0F)).xy;
        const float own_guide = pixels.channel(guide, cell);
        const float own_held = pixels.channel(held, cell);
        const float own_start = begun(cell);
        const auto beside = [&](const uint axis, const int way) {
            const int2 next = pixels.placed(cell + way * axis_unit(axis).xy);
            const auto met = [&] {
                const float slope = 0.5F * float(way) * (own_slope[axis] + read_or(slopes, uint2(next), float4(0.0F))[axis]);
                const float rise = slope + (pixels.channel(guide, next) - own_guide) / pitch[axis];
                const float share = way > 0 ? joint(next, axis) : own_joint[axis];
                const bool open = masked.solved(next);
                const float stood = (open ? begun(next) : pixels.channel(held, next)) - own_start;
                return Border{open ? 0.0F : share * curvature[axis], share * (rise / pitch[axis] - stood * curvature[axis]), open ? share : 0.0F};
            };
            const float drain = (axis == 0U ? problem.across : problem.down) == imaging_poisson_edge_open ? half_cell * curvature[axis] : 0.0F;
            return pixels.holds(next) ? met() : Border{drain, -drain * (own_held - own_start), 0.0F};
        };
        const Border left = beside(0U, -1);
        const Border right = beside(0U, 1);
        const Border above = beside(1U, -1);
        const Border below = beside(1U, 1);
        const float covered = masked.covered(cell);
        const float drain = 2.0F * (curvature.x + curvature.y) * (1.0F - covered) / covered + problem.screening;
        const float asked = problem.load[step.channel] + pixels.channel(source, cell) - drain * (own_held - own_start);
        return float4(asked + left.asked + right.asked + above.asked + below.asked, drain + left.drain + right.drain + above.drain + below.drain, left.share, above.share);
    };

    // --- [FILLER]

    const int2 size = pixels.size();
    const bool2 beyond = cell >= size;
    const float2 stiffness = metal::select(float2(1.0F), float2(int2(texture_extent(wanted)) - size + 1), pixels.joined());
    const auto passing = [&](const uint axis) {
        const int2 unit = axis_unit(axis).xy;
        const int2 first = cell * unit.yx;
        const bool passes = pixels.joined()[axis] && masked.solved(first) && masked.solved(first + (size - 1) * unit);
        return passes ? stiffness[axis] * joint(first, axis) : 0.0F;
    };
    const auto handed = [&] { return float4(0.0F, 0.0F, beyond.x && !beyond.y ? passing(0U) : 0.0F, beyond.y && !beyond.x ? passing(1U) : 0.0F); };
    const bool solved = masked.solved(cell);
    const float4 state = solved ? prepared() : handed();
    const float2 shares = state.zw * (solved ? metal::select(float2(1.0F), stiffness, cell == 0) : float2(1.0F));
    wanted.write(float4(state.x), at);
    write_bound(drains, float4(state.y), at);
    write_bound(faces, float4(shares, float(solved || metal::any(shares > 0.0F)), 1.0F), at);
}

[[kernel]] void imaging_poisson_compose(metal::texture2d<float, metal::access::write> result [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::read>, 4> channels [[texture(1)]],
    metal::texture2d<float, metal::access::read> mask [[texture(5)]],
    metal::texture2d<float, metal::access::read> held [[texture(6)]],
    metal::texture2d<float, metal::access::read> start [[texture(7)]],
    constant imaging_poisson_channel& step [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float begun = read_or(start, at, float4(0.0F)).r;
    const auto found = [&](const uint channel, const float absent) { return metal::is_null_texture(channels[channel]) ? absent : begun + channels[channel].read(at).r; };
    result.write(Masked{{step}, mask}.solved(int2(at)) ? float4(found(0U, 0.0F), found(1U, 0.0F), found(2U, 0.0F), found(3U, 1.0F)) : read_or(held, at, float4(0.0F)), at);
}
