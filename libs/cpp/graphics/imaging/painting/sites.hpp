#pragma once

#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/textures.h"
#else
#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { sites_constant_moments, sites_lanes = 4, sites_strip = 32 };

#ifdef __METAL_VERSION__
constexpr constant float numbered_step = 0x1p-18F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

struct Site_layout {
    packed_float2 extent;
    uint32_t columns;
    uint32_t rows;
    uint32_t stride;
    float stagger;
};

struct Numbered_sum {
    uint32_t lanes[sites_lanes][2];

#ifdef __METAL_VERSION__
    auto total() const device -> float4 { return numbered_step * float4(float(wide_sum(lanes[0])), float(wide_sum(lanes[1])), float(wide_sum(lanes[2])), float(wide_sum(lanes[3]))); }
#endif
};

static_assert(sizeof(Site_layout) == 24U && alignof(Site_layout) == 4U && sizeof(Numbered_sum) == 32U);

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
    float2 extent;
    float2 scale;
    int2 texels;

    Site_table(const uint2 size, const float2 whole)
        : extent(whole), scale(whole / float2(size)), texels(int2(size)) {}

    auto middle(const int2 cell) const -> float2 { return (float2(cell) + 0.5F) * scale; }

    auto cell(const float2 point) const -> int2 { return int2(metal::floor(point / scale)); }

    auto holds(const int2 cell) const -> bool { return metal::all(cell >= 0 && cell < texels); }

    auto number(const int2 cell) const -> uint { return 1U + uint(cell.y * texels.x + cell.x); }

    auto texel(const uint number) const -> uint2 { return uint2((number - 1U) % uint(texels.x), (number - 1U) / uint(texels.x)); }

    auto stored(const Laid_site site) const -> uint4 {
        const half2 shares = half2(site.half_extent / metal::min(extent.x, extent.y));
        const float turn = metal::fract(metal::precise::atan2(site.along.y, site.along.x) / math_tau);
        return uint4(as_type<uint2>(site.middle / extent), as_type<uint>(shares), site.key << 16U | (uint(metal::rint(0x1p16F * turn)) & 0xFFFFU));
    }

    auto read(const metal::texture2d<uint, metal::access::read> sites, const uint2 at) const -> Laid_site {
        const uint4 held = sites.read(at);
        return {as_type<float2>(held.xy) * extent, float2(as_type<half2>(held.z)) * metal::min(extent.x, extent.y), bearing(0x1p-16F * math_tau * float(held.w & 0xFFFFU)), held.w >> 16U};
    }

    auto read(const metal::texture2d<uint, metal::access::read> sites, const uint number) const -> Laid_site { return read(sites, texel(number)); }

    template <typename Owner>
    auto nearest(const metal::texture2d<uint, metal::access::read> sites, const Contours contours, const float2 point, const int stride, const Owner owner) const -> uint {
        struct Nearest {
            float distance;
            uint number;
        };

        constexpr float hidden = 0x1p10F;
        return fold(Steps<9U>(), Nearest{INFINITY, 0U}, [&](const uint index, const Nearest held) {
            const int2 at = cell(point) + stride * (int2(uint2(index % 3U, index / 3U)) - 1);
            const uint number = holds(at) ? owner(at) : 0U;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WHOLE]

template <typename Work>
auto placed(Work work, const scheduling_request& request) -> Work {
    const bool part = work.whole.x != 0U && work.whole.y != 0U;
    work.origin = part ? work.origin : metal_grid_origin{};
    work.whole = part ? work.whole : metal_grid_origin{.x = request.width, .y = request.height};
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

// --- [SITES]

inline auto site_layout(const scheduling_resource& whole, const scheduling_resource& table, float stagger = 0.0F) -> Site_layout {
    return {.extent = {static_cast<float>(whole.extent[0]), static_cast<float>(whole.extent[1])}, .columns = table.extent[0], .rows = table.extent[1], .stride = 1U, .stagger = stagger};
}

inline auto sites_along_rows(scheduling::Plan& plan, const scheduling_resource& whole, const scheduling_resource& table, float stagger, const Solved_stripes& rows) -> scheduling::Resource {
    return plan.run({.function = "imaging_sites_along_rows"}, table, {.resources = {rows.stripes, rows.waves}, .records = {scheduling::Record{site_layout(whole, table, stagger)}}});
}

inline auto site_owners(scheduling::Plan& plan, const scheduling_resource& whole, const scheduling_resource& table, scheduling::Resource sites, scheduling::Resource contours, float farthest)
    -> scheduling::Resource {
    const auto texels = static_cast<std::uint32_t>(std::ceil(farthest * static_cast<float>(table.extent[0]) / static_cast<float>(whole.extent[0])));
    const auto searched = [&](scheduling::Resource owners, std::uint32_t stride) {
        auto layout = site_layout(whole, table);
        layout.stride = stride;
        return plan.run({.function = "imaging_site_owners"},
            scheduling::plane(scheduling_format_r32_uint, table.extent[0], table.extent[1]),
            {.resources = {sites, owners, contours}, .records = {scheduling::Record{layout}}, .reach = {scheduling::Reach{}, scheduling::Reach{}, scheduling::Reach{}}});
    };
    const auto flooded = std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(std::bit_width(texels))) | std::views::reverse,
        scheduling::Resource::none,
        [&](scheduling::Resource owners, std::uint32_t halving) { return searched(owners, 1U << halving); });
    return searched(flooded, 1U);
}

inline auto numbered_sums(scheduling::Plan& plan, scheduling::Resource values, scheduling::Resource numbers, const scheduling_resource& read, std::uint32_t count, bool moments)
    -> scheduling::Resource {
    const auto sums = plan.scratch(scheduling::buffer(std::uint64_t{count} * sizeof(Numbered_sum), true));
    plan.update({.function = "imaging_numbered_sums", .grid = {(read.extent[0] + sites_strip - 1U) / sites_strip, read.extent[1], 1U}, .cut = scheduling_axis_flags_all},
        sums,
        {.resources = {values, numbers}, .records = {scheduling::Record{count}}, .constants = {scheduling::constant(sites_constant_moments, moments)}});
    return sums;
}

}

#pragma clang assume_nonnull end

#endif
