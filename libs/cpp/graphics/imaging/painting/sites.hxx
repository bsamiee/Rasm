#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hxx"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#else
#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>

#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/motion.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT uint32_t sites_constant_moments = 0U;
CONSTANT uint32_t sites_lanes = 4U;
CONSTANT uint32_t sites_strip = 32U;

#ifdef __METAL_VERSION__
constexpr constant float numbered_step = 0x1p-18F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

struct Site_ground {
    Rectilinear_axes axes;
    uint32_t columns;
    uint32_t rows;
    uint32_t margin MEANING("Texels around those on which the sites beside them stand");
    uint32_t stride MEANING("Texels between the neighbors a flood looks at");
    uint32_t count MEANING("Numbers the table of sites holds");

#ifdef __METAL_VERSION__
    auto extent() const -> uint2 { return uint2(columns, rows) + 2U * margin; }

    auto cell(const float2 point) const -> int2 { return int2(metal::floor(axes.texel(point))) + int(margin); }

    auto middle(const uint2 at) const -> float2 { return axes.place(graphics::shading::sample_position(at) - float(margin)); }

    auto holds(const int2 at) const -> bool { return metal::all(at >= 0 && at < int2(extent())); }

    auto moments(const uint2 pixel, const float2 weight) const -> float4 {
        const float2 at = graphics::shading::sample_position(pixel);
        const float2 share = axes.scale(at) / float2(axes.coarse);
        return share.x * share.y * float4(weight.x * axes.place(at), weight);
    }
#endif
};

struct Numbered_sum {
#ifdef __METAL_VERSION__
    uint32_t lanes[sites_lanes][2];

    auto total() const device -> float4 { return numbered_step * float4(float(wide_sum(lanes[0])), float(wide_sum(lanes[1])), float(wide_sum(lanes[2])), float(wide_sum(lanes[3]))); }
#else
    std::array<std::array<uint32_t, 2>, sites_lanes> lanes;
#endif
};

static_assert(sizeof(Site_ground) == 68U && alignof(Site_ground) == 4U && sizeof(Numbered_sum) == 32U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

namespace graphics::imaging {

struct Laid_sites {
    scheduling_resource content{};
    scheduling::Resource table{};
    scheduling::Resource contours{};

    auto plane(scheduling_format format) const -> scheduling_resource { return scheduling::standing_whole(scheduling::plane(format, content.extent[0], content.extent[1])); }
};

struct Site_work {
    struct Roles {
        std::uint32_t table;
        std::uint32_t contours;
        std::uint32_t rows;
        std::uint32_t guides;
        std::uint32_t detail;
    };

    Roles roles;
    imaging_stripes rows;
    Site_ground ground;
    scheduling_resource whole;
    scheduling_resource stated;
    float farthest;

    static auto table(std::uint32_t width, std::uint32_t height) -> scheduling_resource { return scheduling::standing_whole(scheduling::plane(scheduling_format_rgba32_uint, width, height)); }

    static auto of(const auto& work, float height, float proportion, Roles roles, packed_float4 detailed = {}, bool pointed = false) -> Site_work {
        const auto& rows = work.rows;
        const auto& weights = rows.weights;
        const auto middle = 1.0F / rows.finest;
        const auto weighed = [&](float weight) { return (1.0F - middle) * weight; };
        const auto closer = [&](float crowding) { return std::pow(rows.finest, pointed ? 1.0F : crowding); };
        const auto density = std::max(closer(rows.crowding.x), closer(rows.crowding.y) / proportion);
        const auto plain = std::max(1.0F, 1.0F / proportion);
        const bool refines = detailed.z > detailed.x && detailed.w > detailed.y && density > plain;
        const auto over = Stripe_grid::over(work.whole.x, work.whole.y, height, refines ? plain : density);
        const auto grid = refines ? over.refined(height / imaging_stripes_texels(density), detailed) : over;
        constexpr auto uneven = 1.5F;
        const bool spreads = pointed || std::min({weights.x, weights.y, weights.z, weights.w, rows.ground}) < 0.0F;
        const auto farthest = 0.5F * height * std::hypot(proportion, 1.0F) * (spreads ? std::max(rows.finest, uneven) : uneven);
        const auto left = shading_grid_longest_side - std::min<std::uint32_t>(std::max(grid.width, grid.height), shading_grid_longest_side);
        const auto margin = std::min(static_cast<std::uint32_t>(std::ceil(farthest / std::min(grid.axes.coarse.x, grid.axes.coarse.y))), left / 2U);
        return {
            .roles = roles,
            .rows =
                {.spacing = height,
                    .pitch = proportion,
                    .stagger = rows.stagger,
                    .angle = rows.turn,
                    .crowding = rows.crowding,
                    .middle = middle,
                    .reach = rows.finest,
                    .tone = {weighed(weights.x), weighed(weights.y), weighed(weights.z), weighed(weights.w)},
                    .ground = middle + weighed(rows.ground),
                    .course = work.course},
            .ground = {.axes = grid.axes, .columns = grid.width, .rows = grid.height, .margin = margin, .stride = 1U},
            .whole = scheduling::plane(scheduling_format_any, work.whole.x, work.whole.y),
            .stated = table(work.texels.x, work.texels.y),
            .farthest = farthest
        };
    }

    auto sites(scheduling::Plan& plan, scheduling::Resource picture, const auto& lay) const -> Laid_sites {
        const auto held = [&] {
            const auto contours = scheduling::standing_whole(scheduling::plane(scheduling_format_any, 0U, 0U));
            return Laid_sites{.content = stated, .table = plan.required(roles.table, stated), .contours = plan.supplied(roles.contours, contours)};
        };
        const auto made = [&] {
            auto lead = led(plan, rows, roles.guides, picture, whole.extent[0], whole.extent[1]);
            lead.contours = plan.delivered(roles.contours, lead.contours);
            const auto& [content, made_table, contours] = lay(lead);
            return Laid_sites{.content = content, .table = plan.delivered(roles.table, made_table), .contours = contours};
        };
        return plan.holds(roles.table) ? held() : made();
    }

    auto along(scheduling::Plan& plan, const Rows_lead& lead) const -> Laid_sites {
        const auto content = table(ground.columns, ground.rows);
        const auto detail = plan.supplied(roles.detail, whole);
        const Stripe_grid grid{.width = ground.columns, .height = ground.rows, .axes = ground.axes};
        const auto [solved, waves] = stripes(plan, rows, grid, lead, detail, Stripe_pairs{.first = 0U, .stripes = roles.rows, .waves = roles.rows});
        const auto laid =
            plan.run({.function = "imaging_sites_along_rows"}, content, {.resources = {solved, waves}, .records = {scheduling::Record{Stripe_pass{.rows = rows, .axes = ground.axes, .level = 0U}}}});
        return {.content = content, .table = laid, .contours = lead.contours};
    }

    auto owners(scheduling::Plan& plan, const Laid_sites& laid) const -> scheduling::Resource;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WHOLE]

template <typename Work>
auto placed(const Work& stated, const scheduling_request& request) -> Work {
    auto work = stated;
    const bool part = work.whole.x != 0U && work.whole.y != 0U;
    work.origin = part ? stated.origin : shading_kernel_origin{};
    work.whole = scheduling::whole_of(work, request);
    return work;
}

template <typename Work>
auto lies_in_whole(const Work& work, const scheduling_request& request, std::uint32_t guides) -> std::expected<void, scheduling_refusal> {
    const bool moves = scheduling::includes(request.held, guides + imaging_guide_motion);
    return scheduling::every(
        scheduling::sized(request, std::numeric_limits<std::uint16_t>::max()), scheduling::inside_whole(work, request), motion_span(work.course.motion, moves, "course.motion.span"));
}

inline auto counted_cells(const shading_kernel_origin& stated, const shading_kernel_origin& whole, float width, float height) -> shading_kernel_origin {
    const auto fitted = [](std::uint32_t pixels, float pitch) static {
        return static_cast<std::uint32_t>(std::clamp(std::nearbyint(static_cast<float>(pixels) / pitch), 1.0F, static_cast<float>(pixels)));
    };
    return stated.x != 0U && stated.y != 0U ? stated : shading_kernel_origin{.x = fitted(whole.x, width), .y = fitted(whole.y, height)};
}

// --- [SITES]

inline auto Site_work::owners(scheduling::Plan& plan, const Laid_sites& laid) const -> scheduling::Resource {
    const auto columns = ground.columns + 2U * ground.margin;
    const auto height = ground.rows + 2U * ground.margin;
    const auto claims = plan.scratch(scheduling::buffer<std::uint32_t>(std::uint64_t{columns} * height, true));
    plan.update(scheduling::Plan::spread_over({.function = "imaging_site_claims"}, laid.content), claims, {.resources = {laid.table}, .records = {scheduling::Record{ground}}});
    const auto searched = [&](scheduling::Resource prior, std::uint32_t stride) {
        auto step = ground;
        step.stride = stride;
        return plan.run({.function = "imaging_site_owners"},
            scheduling::standing_whole(scheduling::plane(scheduling_format_r32_uint, columns, height)),
            {.resources = {laid.table, prior, laid.contours, claims}, .records = {scheduling::Record{step}}});
    };
    const auto finest = ground.axes.length.x > 0.0F ? ground.axes.fine.x : ground.axes.coarse.x;
    const auto halvings = std::bit_width(static_cast<std::uint32_t>(std::ceil(farthest / finest)));
    const auto flooded = std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(halvings)) | std::views::reverse,
        scheduling::Resource::none,
        [&](scheduling::Resource held, std::uint32_t halving) { return searched(held, 1U << halving); });
    return searched(flooded, 1U);
}

// --- [SUMS]

inline auto pixels_of(const scheduling_resource& picture, std::uint32_t count) -> Site_ground {
    const packed_float2 whole{static_cast<float>(picture.extent[0]), static_cast<float>(picture.extent[1])};
    return {.axes = {.whole = whole, .coarse = {1.0F, 1.0F}, .fine = {1.0F, 1.0F}}, .columns = picture.extent[0], .rows = picture.extent[1], .stride = 1U, .count = count};
}

inline auto numbered_sums(scheduling::Plan& plan, scheduling::Resource values, scheduling::Resource numbers, const Site_ground& ground, bool moments) -> scheduling::Resource {
    const auto sums = plan.scratch(scheduling::buffer<Numbered_sum>(ground.count, true));
    plan.update({.function = "imaging_numbered_sums", .grid = {(ground.columns + sites_strip - 1U) / sites_strip, ground.rows, 1U}, .cut = scheduling_axis_flags_all},
        sums,
        {.resources = {values, numbers}, .records = {scheduling::Record{ground}}, .constants = {scheduling::constant(sites_constant_moments, moments)}});
    return sums;
}

}

#pragma clang assume_nonnull end

#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Laid_site {
    float2 middle;
    float2 half_extent;
    float2 along;
    uint key;

    auto laid() const -> bool { return metal::all(half_extent > 0.0F); }

    auto framed(const float2 offset) const -> float2 { return offset * rotation(along); }

    auto turned(const float2 local) const -> float2 { return rotation(along) * local; }

    auto apart(const float2 offset) const -> float {
        const float2 shares = metal::abs(framed(offset)) / half_extent;
        return metal::max(shares.x, shares.y);
    }

    auto side_facing(const float2 offset) const -> float2 {
        const float2 local = framed(offset);
        const float2 shares = metal::abs(local) / half_extent;
        return turned(shares.x > shares.y ? float2(metal::copysign(1.0F, local.x), 0.0F) : float2(0.0F, metal::copysign(1.0F, local.y)));
    }
};

struct Site_table {
    uint2 texels;
    float2 whole;

    auto side() const -> float { return metal::min(whole.x, whole.y); }

    auto index(const uint2 at) const -> uint { return at.y * texels.x + at.x; }

    auto number(const uint2 at) const -> uint { return index(at) + 1U; }

    auto texel(const uint number) const -> uint2 { return uint2((number - 1U) % texels.x, (number - 1U) / texels.x); }

    auto stored(const Laid_site site) const -> uint4 {
        const float turn = metal::fract(metal::precise::atan2(site.along.y, site.along.x) / math_tau);
        return uint4(as_type<uint2>(site.middle / whole), as_type<uint>(half2(site.half_extent / side())), site.key << 16U | (uint(metal::rint(0x1p16F * turn)) & 0xFFFFU));
    }

    auto read(const metal::texture2d<uint, metal::access::read> sites, const uint2 at) const -> Laid_site {
        const uint4 held = sites.read(at);
        return {as_type<float2>(held.xy) * whole, float2(as_type<half2>(held.z)) * side(), bearing(0x1p-16F * math_tau * float(held.w & 0xFFFFU)), held.w >> 16U};
    }

    auto read(const metal::texture2d<uint, metal::access::read> sites, const uint number) const -> Laid_site { return read(sites, texel(number)); }

    template <typename Owner>
    auto nearest(const metal::texture2d<uint, metal::access::read> sites, const Contours contours, const Site_ground ground, const float2 point, const Owner owner) const -> uint {
        struct Nearest {
            float distance;
            uint number;
        };

        constexpr float hidden = 0x1p10F;
        const int2 center = ground.cell(point);
        return fold(Steps<9U>(), Nearest{INFINITY, 0U}, [&](const uint step, const Nearest held) {
            const int2 at = center + int(ground.stride) * (int2(uint2(step % 3U, step / 3U)) - 1);
            const uint number = ground.holds(at) ? owner(uint2(at)) : 0U;
            const auto measured = [&] {
                const Laid_site site = read(sites, number);
                const float apart = site.apart(point - site.middle);
                const float seen = apart < held.distance && contours.part(point, site.middle) ? apart + hidden : apart;
                return seen < held.distance ? Nearest{seen, number} : held;
            };
            return number != 0U && number != held.number ? measured() : held;
        }).number;
    }
};

#endif
