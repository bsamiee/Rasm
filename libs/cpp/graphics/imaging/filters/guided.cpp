#include "guided.hxx"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <span>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "guided.h"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::as_role;
using scheduling::constant;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Averaging {
    bool down{};
    bool fitted{};
};

struct Averages {
    imaging_guided_filter filter;
    std::uint32_t reduction;
    bool scalar;
    bool colored;

    explicit Averages(const imaging_guided_filter& stated)
        : filter{stated},
          reduction{
              stated.reduction != 0U ? stated.reduction
              : stated.radius >= 16U ? 4U
              : stated.radius >= 8U  ? 2U
                                     : 1U
          },
          scalar{stated.scalar != 0U},
          colored{stated.guide.color > 0.0F} {}

    auto cells() const -> std::uint16_t { return static_cast<std::uint16_t>(1U + (filter.radius - 1U) / reduction); }

    auto sums(const Plan& plan) const -> scheduling_resource { return layers(plan, scalar ? (colored ? 4U : 2U) : (colored ? 7U : 3U)); }

    auto lines(const Plan& plan) const -> scheduling_resource { return layers(plan, scalar ? 1U : (colored ? 4U : 2U)); }

    auto pass(Plan& plan, std::span<const char> function, const scheduling_resource& output, std::initializer_list<Resource> reads, Reach reach, Averaging averaging = {}) const -> Resource {
        return plan.run({.function = function.data()},
            output,
            {.resources = reads,
                .records = {Record{imaging_guided{.guide = filter.guide, .tolerance = filter.tolerance * filter.tolerance, .radius = static_cast<float>(cells())}}},
                .constants =
                    {constant(imaging_guided_constant_scalar, scalar),
                        constant(imaging_guided_constant_colored, colored),
                        constant(imaging_guided_constant_column, averaging.down),
                        constant(imaging_guided_constant_fitted, averaging.fitted)},
                .reach = std::vector(reads.size(), reach)});
    }

    auto rows(Plan& plan, const Guided_pictures& pictures) const -> Resource {
        const auto cell = static_cast<std::uint16_t>(reduction);
        const auto measured = pass(plan, "imaging_guided_moments", sums(plan), {pictures.picture, pictures.guide, pictures.weights}, {.across = cell, .down = cell});
        return pass(plan, "imaging_guided_average", sums(plan), {measured}, {.across = cells()});
    }

private:
    auto layers(const Plan& plan, std::uint32_t count) const -> scheduling_resource {
        const auto whole = plan.picture(scheduling_format_rgba32_float);
        auto content = plane(whole.format, 1U + (whole.extent[0] - 1U) / reduction, 1U + (whole.extent[1] - 1U) / reduction);
        content.kind = scheduling_resource_kind_planes;
        content.extent[2] = count;
        content.step = reduction;
        return content;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_guided_filter& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within_limits(settings, settings.tolerance, settings.radius, settings.reduction, settings.guide.color, settings.guide.black).transform([&] {
        Plan plan{request, imaging_guided_role_smoothed};
        const auto any = plan.picture(scheduling_format_any);
        const Averages averages{settings};
        const auto picture = plan.required(imaging_guided_role_picture, any);
        const auto guide = plan.holds(imaging_guided_role_guide) ? plan.required(imaging_guided_role_guide, any_size(any)) : picture;
        const auto rows = averages.rows(plan, {.picture = picture, .guide = guide, .weights = plan.supplied(imaging_guided_role_weights, any_size(any))});
        const auto fitted = averages.pass(plan, "imaging_guided_average", averages.lines(plan), {rows}, {.down = averages.cells()}, {.down = true, .fitted = true});
        const auto smoothed = averages.pass(plan, "imaging_guided_average", averages.lines(plan), {fitted}, {.across = averages.cells()});
        const auto finished = averages.pass(plan, "imaging_guided_average", averages.lines(plan), {smoothed}, {.down = averages.cells()}, {.down = true});
        plan.deliver(imaging_guided_role_smoothed, averages.pass(plan, "imaging_guided", as_role(imaging_guided_role_smoothed, any), {guide, finished}, {.across = 1U, .down = 1U}));
        return plan;
    });
}

}

auto guided_sums(Plan& plan, const imaging_guided_filter& filter, const Guided_pictures& pictures) -> Resource {
    const Averages averages{filter};
    return averages.pass(plan, "imaging_guided_average", averages.sums(plan), {averages.rows(plan, pictures)}, {.down = averages.cells()}, {.down = true});
}

extern "C" auto imaging_guided_filter_plan(const imaging_guided_filter* filter, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*filter, *request); }, storage, size, refusal);
}

}
