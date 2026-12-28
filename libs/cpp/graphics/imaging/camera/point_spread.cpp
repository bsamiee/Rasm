#include "point_spread.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/color/spectra.h"
#include "lens.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t widest_texture = 16384U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Sampling {
    std::uint32_t pupil;
    std::uint32_t finer;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SAMPLING]

auto sampled(const imaging_diffraction& diffraction, const scheduling_request& request) -> Sampling {
    constexpr float margin = 1.5F;
    constexpr float least = 256.0F;
    constexpr float samples_per_wave = 8.0F;
    constexpr float finest = 8.0F;
    const auto narrowest = diffraction.radius * (1.0F - diffraction.dispersion * (1.0F - visible_light.shortest / visible_light.longest));
    const auto turns = airy_zero * diffraction.iris.circumradius / (std::numbers::pi_v<float> * narrowest);
    const auto width = static_cast<float>(request.width) / diffraction.iris.squeeze;
    const auto height = static_cast<float>(request.height);
    const auto side = std::max(static_cast<float>(request.width), height);
    return {
        .pupil = static_cast<std::uint32_t>(std::clamp(std::ceil(margin * std::max(width, height) * turns), least, float{imaging_diffraction_pupil_limit})),
        .finer = static_cast<std::uint32_t>(
            std::clamp(std::ceil(0.5F * samples_per_wave * turns / std::min(diffraction.iris.squeeze, 1.0F)), 1.0F, std::clamp(std::floor(float{widest_texture} / side), 1.0F, finest)))
    };
}

auto axis(const Sampling& sampling, std::uint32_t pixels, float squeeze) -> imaging_diffraction_axis {
    const auto finer = static_cast<float>(sampling.finer);
    return {.spacing = 1.0F / finer, .middle = finer * (static_cast<float>(pixels / 2U) + 0.5F) - 0.5F, .squeeze = squeeze};
}

// --- [WAVES]

auto prepared_pupil(Plan& plan, const imaging_diffraction& diffraction, const Sampling& sampling, Resource picture) -> Resource {
    const auto content = plane(scheduling_format_rgba16_float, sampling.pupil, sampling.pupil);
    const auto drawn = [&](Plan& made, Resource shape) {
        return made.run({.function = "imaging_diffraction_pupil"}, as_role(imaging_diffraction_role_pupil, content), {.resources = {shape}, .records = {Record{diffraction}}});
    };
    return picture != Resource::none ? drawn(plan, picture) : plan.prepared(imaging_diffraction_role_pupil, content, [&](Plan& made) { return drawn(made, Resource::none); });
}

auto transformed(Plan& plan, const imaging_diffraction& diffraction, Resource waves, std::uint32_t summed, const imaging_diffraction_axis& along, const scheduling_resource& turned) -> Resource {
    return plan.run({.function = "imaging_diffraction_transform", .grid = {turned.extent[1], turned.extent[0], 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(summed)},
        turned,
        {.resources = {waves}, .records = {Record{diffraction}, Record{along}}});
}

// --- [PLANS]

auto planned(const imaging_diffraction& diffraction, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr double least = std::numeric_limits<float>::min();
    constexpr double most = std::numeric_limits<float>::max();
    return within("width", request.width, 1.0, widest_texture)
        .and_then([&] { return within("height", request.height, 1.0, widest_texture); })
        .and_then([&] { return within("radius", diffraction.radius, least, most); })
        .and_then([&] { return within("dispersion", diffraction.dispersion, 0.0, 1.0); })
        .and_then([&] { return within("iris.squeeze", diffraction.iris.squeeze, least, most); })
        .and_then([&] { return within("iris.circumradius", diffraction.iris.circumradius, least, most); })
        .transform([&] {
            Plan plan{request, imaging_diffraction_role_picture};
            const auto picture = plan.supplied(imaging_diffraction_role_aperture, plane(scheduling_format_any, 0U, 0U));
            const bool drawn = picture != Resource::none || plan.holds(imaging_diffraction_role_pupil) || plan.wants(imaging_diffraction_role_pupil) || !lens_glass_clear(diffraction.glass);
            const auto sampling = sampled(diffraction, request);
            const auto pupil = drawn ? prepared_pupil(plan, diffraction, sampling, picture) : Resource::none;
            const auto waves = [&] {
                const auto columns = sampling.finer * request.width;
                const auto rows = sampling.finer * request.height;
                const auto across =
                    transformed(plan, diffraction, pupil, sampling.pupil, axis(sampling, request.width, diffraction.iris.squeeze), plane(scheduling_format_rgba32_float, sampling.pupil, columns));
                return transformed(plan, diffraction, across, sampling.pupil, axis(sampling, request.height, 1.0F), plane(scheduling_format_rgba16_float, columns, rows));
            };
            plan.run({.function = "imaging_diffraction_star"},
                as_role(imaging_diffraction_role_picture, plane(scheduling_format_any, request.width, request.height)),
                {.resources = {drawn ? waves() : Resource::none}, .records = {Record{diffraction}}});
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_diffraction_plan(const imaging_diffraction* diffraction, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*diffraction, *request); }, storage, size, refusal);
}
