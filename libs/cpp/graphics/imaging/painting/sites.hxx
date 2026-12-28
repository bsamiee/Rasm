#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hxx"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/textures.h"
#else
#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>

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

    MEANING("Room a texel stands for, against that of a coarse one, and none in the margin") auto room(const uint2 at) const -> float {
        const float2 share = axes.scale(graphics::shading::sample_position(at) - float(margin)) / float2(axes.coarse);
        return metal::all(at - margin < uint2(columns, rows)) ? share.x * share.y : 0.0F;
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

#ifdef __METAL_VERSION__

struct Laid_site {
    float2 middle;
    float2 half_extent;
    float2 along;
    uint key;

    auto laid() const -> bool { return half_extent.x > 0.0F && half_extent.y > 0.0F; }

    auto framed(const float2 offset) const -> float2 { return float2(metal::dot(offset, along), wedge(along, offset)); }

    auto turned(const float2 local) const -> float2 { return local.x * along + local.y * float2(-along.y, along.x); }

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

    auto number(const uint2 at) const -> uint { return 1U + at.y * texels.x + at.x; }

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
        return fold(Steps<9U>(), Nearest{INFINITY, 0U}, [&](const uint index, const Nearest held) {
            const int2 at = ground.cell(point) + int(ground.stride) * (int2(uint2(index % 3U, index / 3U)) - 1);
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

#else

#pragma clang assume_nonnull begin

namespace graphics::imaging {

struct Site_work {
    struct Roles {
        std::uint32_t table;
        std::uint32_t contours;
        std::uint32_t rows;
        std::uint32_t guides;
    };

    scheduling_resource whole;
    imaging_rows rows;
    imaging_course course;
    packed_float4 detailed;
    float height;
    float proportion;
    bool pointed;
    Roles roles;

    auto stripes() const -> imaging_stripes {
        const auto middle = 1.0F / rows.finest;
        const auto weighed = [&](float weight) { return (1.0F - middle) * weight; };
        return {
            .spacing = height,
            .pitch = proportion,
            .stagger = rows.stagger,
            .angle = rows.turn,
            .crowding = rows.crowding,
            .middle = middle,
            .reach = rows.finest,
            .tone = {weighed(rows.weights.x), weighed(rows.weights.y), weighed(rows.weights.z), weighed(rows.weights.w)},
            .ground = middle + weighed(rows.ground),
            .course = course
        };
    }

    auto closest() const -> float {
        const auto closer = [&](float crowding) { return std::pow(rows.finest, pointed ? 1.0F : crowding); };
        return std::max(closer(rows.crowding.x), closer(rows.crowding.y) / proportion);
    }

    auto farthest() const -> float {
        constexpr auto uneven = 1.5F;
        const auto& weights = rows.weights;
        const bool spreads = pointed || std::min({weights.x, weights.y, weights.z, weights.w, rows.ground}) < 0.0F;
        return 0.5F * height * std::hypot(proportion, 1.0F) * (spreads ? std::max(rows.finest, uneven) : uneven);
    }

    auto grid() const -> Stripe_grid {
        const auto plain = std::max(1.0F, 1.0F / proportion);
        const bool refines = detailed.z > detailed.x && detailed.w > detailed.y && closest() > plain;
        const auto over = Stripe_grid::over(whole.extent[0], whole.extent[1], height, refines ? plain : closest());
        return refines ? over.refined(height / imaging_stripes_texels(closest()), detailed) : over;
    }

    auto ground(std::uint32_t count = 0U) const -> Site_ground {
        const auto over = grid();
        const auto left = shading_grid_longest_side - std::min<std::uint32_t>(std::max(over.width, over.height), shading_grid_longest_side);
        const auto margin = std::min(static_cast<std::uint32_t>(std::ceil(farthest() / std::min(over.axes.coarse.x, over.axes.coarse.y))), left / 2U);
        return {.axes = over.axes, .columns = over.width, .rows = over.height, .margin = margin, .stride = 1U, .count = count};
    }
};

struct Laid_sites {
    scheduling::Resource table{};
    scheduling_resource content{};
    scheduling::Resource contours{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WHOLE]

template <typename Work>
auto placed(Work work, const scheduling_request& request) -> Work {
    const bool part = work.whole.x != 0U && work.whole.y != 0U;
    work.origin = part ? work.origin : shading_kernel_origin{};
    work.whole = part ? work.whole : shading_kernel_origin{.x = request.width, .y = request.height};
    return work;
}

template <typename Work>
auto lies_in_whole(const Work& work, const scheduling_request& request, std::uint32_t guides) -> std::expected<void, scheduling_refusal> {
    const bool moves = scheduling::includes(request.held, guides + imaging_guide_motion);
    return scheduling::every(scheduling::sized(request, std::numeric_limits<std::uint16_t>::max()),
        scheduling::within("origin.x", work.origin.x, 0.0, static_cast<double>(work.whole.x) - request.width),
        scheduling::within("origin.y", work.origin.y, 0.0, static_cast<double>(work.whole.y) - request.height),
        scheduling::within("course.motion.span", moves ? std::abs(double{work.course.motion.span}) : 1.0, scheduling::least_normal, scheduling::greatest_finite));
}

inline auto fitted(std::uint32_t pixels, float pitch) -> std::uint32_t {
    return static_cast<std::uint32_t>(std::clamp(std::nearbyint(static_cast<float>(pixels) / pitch), 1.0F, static_cast<float>(pixels)));
}

inline auto counted_cells(const shading_kernel_origin& stated, const shading_kernel_origin& whole, float width, float height) -> shading_kernel_origin {
    return stated.x != 0U && stated.y != 0U ? stated : shading_kernel_origin{.x = fitted(whole.x, width), .y = fitted(whole.y, height)};
}

inline auto table_of(std::uint32_t width, std::uint32_t height) -> scheduling_resource { return scheduling::standing_whole(scheduling::plane(scheduling_format_rgba32_uint, width, height)); }

// --- [SITES]

inline auto lead_of(scheduling::Plan& plan, const Site_work& work, scheduling::Resource picture) -> Rows_lead {
    auto lead = led(plan, work.stripes(), work.roles.guides, picture, work.whole.extent[0], work.whole.extent[1]);
    lead.contours = lead.contours == scheduling::Resource::none ? lead.contours : plan.delivered(work.roles.contours, lead.contours);
    return lead;
}

inline auto sites_along_rows(scheduling::Plan& plan, const Site_work& work, const Rows_lead& lead, scheduling::Resource detail, bool settled) -> Laid_sites {
    const auto rows = work.stripes();
    const auto grid = work.grid();
    const auto table = table_of(grid.width, grid.height);
    const auto [solved, waves] = stripes(plan, rows, grid, lead, detail, Stripe_pairs{.first = 0U, .stripes = work.roles.rows, .waves = work.roles.rows});
    const auto laid = plan.run({.function = "imaging_sites_along_rows"},
        settled ? scheduling::as_role(work.roles.table, table) : table,
        {.resources = {solved, waves}, .records = {scheduling::Record{Stripe_pass{.rows = rows, .axes = grid.axes, .level = 0U}}}});
    return {.table = laid, .content = table, .contours = lead.contours};
}

inline auto owners_of(scheduling::Plan& plan, const Site_work& work, const Laid_sites& laid) -> scheduling::Resource {
    auto ground = work.ground();
    const auto columns = ground.columns + 2U * ground.margin;
    const auto rows = ground.rows + 2U * ground.margin;
    const auto claims = plan.scratch(scheduling::buffer(std::uint64_t{columns} * rows * sizeof(std::uint32_t), true));
    plan.update({.function = "imaging_site_claims", .grid = {laid.content.extent[0], laid.content.extent[1], 1U}, .cut = scheduling_axis_flags_all},
        claims,
        {.resources = {laid.table}, .records = {scheduling::Record{ground}}});
    const auto searched = [&](scheduling::Resource owners, std::uint32_t stride) {
        ground.stride = stride;
        return plan.run({.function = "imaging_site_owners"},
            scheduling::standing_whole(scheduling::plane(scheduling_format_r32_uint, columns, rows)),
            {.resources = {laid.table, owners, laid.contours, claims}, .records = {scheduling::Record{ground}}});
    };
    const auto finest = ground.axes.length.x > 0.0F ? ground.axes.fine.x : ground.axes.coarse.x;
    const auto halvings = std::bit_width(static_cast<std::uint32_t>(std::ceil(work.farthest() / finest)));
    const auto flooded = std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(halvings)) | std::views::reverse,
        scheduling::Resource::none,
        [&](scheduling::Resource held, std::uint32_t halving) { return searched(held, 1U << halving); });
    return searched(flooded, 1U);
}

// --- [SUMS]

inline auto pixels_of(const scheduling_resource& picture, std::uint32_t count) -> Site_ground {
    const auto grid = Stripe_grid::over(picture.extent[0], picture.extent[1], imaging_stripes_texels(1.0F));
    return {.axes = grid.axes, .columns = grid.width, .rows = grid.height, .margin = 0U, .stride = 1U, .count = count};
}

inline auto numbered_sums(scheduling::Plan& plan, scheduling::Resource values, scheduling::Resource numbers, const Site_ground& ground, bool moments) -> scheduling::Resource {
    const auto sums = plan.scratch(scheduling::buffer(std::uint64_t{ground.count} * sizeof(Numbered_sum), true));
    const auto columns = ground.columns + 2U * ground.margin;
    plan.update({.function = "imaging_numbered_sums", .grid = {(columns + sites_strip - 1U) / sites_strip, ground.rows + 2U * ground.margin, 1U}, .cut = scheduling_axis_flags_all},
        sums,
        {.resources = {values, numbers}, .records = {scheduling::Record{ground}}, .constants = {scheduling::constant(sites_constant_moments, moments)}});
    return sums;
}

inline auto rooms_of(scheduling::Plan& plan, const Site_work& work, const Laid_sites& laid) -> scheduling::Resource {
    return numbered_sums(plan, scheduling::Resource::none, owners_of(plan, work, laid), work.ground(laid.content.extent[0] * laid.content.extent[1]), true);
}

}

#pragma clang assume_nonnull end

#endif
