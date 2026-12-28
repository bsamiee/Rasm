#include "neural_network.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::constant;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::memory;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::storage;
using scheduling::supplies;
using scheduling::texture;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Evaluated {
    std::vector<Resource> pictures{};
    std::size_t weights{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto passes_of(std::span<const imaging_neural_layer> layers) {
    return std::views::indices(layers.size()) | std::views::transform([layers](std::size_t at) { return neural_pass_after(at == 0U ? 0U : layers[at - 1U].targets, layers[at]); });
}

// --- [REFUSALS]

auto shaped(const imaging_neural_layer& layer, std::uint32_t before, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    const bool weighs = layer.weighs != 0U;
    const auto width = layer.width <= 32U ? 32U : 64U;
    const auto positive = [row](scheduling::Control_name control, float value) { return within(control, value, 0.0, greatest_finite, row); };
    return every(within("layers.width", layer.width, width, width, row),
        within("layers.hidden", layer.hidden, 0U, neural_products - 1U, row),
        within("layers.targets", layer.targets, 1U, weighs ? 1U : std::min(std::uint32_t{neural_pictures}, width / 4U), row),
        within("layers.guides", layer.guides, before == 0U ? 1U : 0U, neural_pictures - before, row),
        within("layers.side", layer.side, layer.side | 1U, weighs ? std::sqrt(width) : 9.0, row),
        positive("layers.slope", layer.slope),
        positive("layers.spacing", layer.spacing),
        positive("layers.narrowing", layer.narrowing),
        positive("layers.widening", layer.widening),
        positive("layers.kept", layer.kept))
        .and_then([&] { return within("layers.guides", neural_pass_after(before, layer).inputs, width, neural_inputs, row); });
}

auto gridded(const imaging_neural_grade& grade, std::uint32_t slices, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    return every(supplies(request, imaging_neural_role_picture, "picture"),
        within("layers.targets", slices, std::max(4U, (slices + 1U) / 2U * 2U), neural_pictures),
        within("grade.across", grade.across, 1.0, grid_longest_side),
        within("grade.down", grade.down, 1.0, grid_longest_side),
        within("grade.range", std::abs(double{grade.range.y} - double{grade.range.x}), least_normal, greatest_finite),
        within("grade.stops.x", grade.stops.x, -greatest_finite, greatest_finite),
        within("grade.stops.y", grade.stops.y, -greatest_finite, greatest_finite),
        entry_within_limits<&imaging_neural_network::grade>(grade, 0U, grade.strength));
}

auto carried(const imaging_neural_network& network, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double most_layers = std::numeric_limits<std::uint64_t>::digits - imaging_neural_role_weights;
    const auto layers = borrowed(network.layers, network.layer_count);
    const auto weights = borrowed(network.weights, network.weight_count);
    return every(sized(request), within("layer_count", network.layer_count, 1.0, most_layers))
        .and_then([&] { return each_row(layers, [&](const imaging_neural_layer& layer, std::uint32_t row) { return shaped(layer, row == 1U ? 0U : layers[row - 2U].targets, row); }); })
        .and_then([&] {
            const auto guides = std::ranges::max(layers | std::views::transform(&imaging_neural_layer::guides));
            return each_row(std::views::indices(guides), [&](std::uint32_t guide, std::uint32_t row) { return supplies(request, imaging_neural_role_guide + guide, "guides", true, row); });
        })
        .and_then([&] {
            const auto stated = std::ranges::fold_left(passes_of(layers) | std::views::transform(neural_weight_count), 0UZ, std::plus{});
            const auto finite = [](float weight) static { return std::isfinite(weight); };
            const auto known = std::ranges::distance(weights.begin(), std::ranges::find_if_not(weights, finite));
            return every(within("weight_count", network.weight_count, stated, stated), within("weights", known, stated, stated));
        })
        .and_then([&] { return each_row(borrowed(network.grade, 1UZ), [&](const imaging_neural_grade& grade, std::uint32_t) { return gridded(grade, layers.back().targets, request); }); });
}

// --- [LAYERS]

auto kept_weights(Plan& plan, const imaging_neural_pass& pass, std::span<const float> weights, std::uint32_t role) -> Resource {
    const auto numbers = (neural_row_weights(pass) + pass.layer.hidden + 1U) * pass.layer.width;
    const auto content = scheduling::buffer(std::uint64_t{numbers} * neural_weight_size);
    return plan.prepared(role, content, [&](Plan& made) {
        const auto stored = made.result(role, content);
        made.update(
            {.function = "imaging_neural_weights", .grid = {static_cast<std::uint32_t>(weights.size()), 1U, 1U}}, stored, {.records = {Record{weights}, Record{pass}}}, scheduling_access_written);
        return stored;
    });
}

auto planned(const imaging_neural_network& network, const scheduling_request& request) -> Plan {
    const auto layers = borrowed(network.layers, network.layer_count);
    const auto weights = borrowed(network.weights, network.weight_count);
    const auto grade = borrowed(network.grade);
    Plan plan{request, grade ? imaging_neural_role_graded : imaging_neural_role_target};
    const auto any = plan.picture(scheduling_format_any);
    const auto content = grade ? plane(scheduling_format_rgba16_float, grade->across, grade->down) : plan.picture(scheduling_format_rgba16_float);
    const auto sliced = [&] {
        auto cells = content;
        cells.kind = scheduling_resource_kind_planes;
        cells.extent[2] = layers.back().targets;
        return plan.scratch(cells);
    };
    const auto cells = grade ? sliced() : Resource::none;
    const auto guides = std::views::indices(std::ranges::max(layers | std::views::transform(&imaging_neural_layer::guides)))
                        | std::views::transform([&](std::uint32_t guide) { return plan.required(imaging_neural_role_guide + guide, plane(scheduling_format_any, 0U, 0U)); })
                        | std::ranges::to<std::vector>();
    const auto groups = [](std::uint32_t pixels, std::uint32_t threads) static { return (pixels + threads - 1U) / threads; };
    const auto evaluated = [&](const Evaluated& held, std::uint32_t index) {
        const auto& layer = layers[index];
        const bool last = index + 1U == layers.size();
        const auto pass = neural_pass_after(static_cast<std::uint32_t>(held.pictures.size()), layer);
        const auto own = weights.subspan(held.weights, neural_weight_count(pass));
        const auto made = std::views::indices(layer.targets) | std::views::transform([&](std::uint32_t target) {
            return !last ? plan.scratch(content) : grade ? cells : plan.result(imaging_neural_role_target + target, any);
        }) | std::ranges::to<std::vector>();
        std::vector arguments{
            storage(1U, kept_weights(plan, pass, own, imaging_neural_role_weights + index)), memory(0U, std::uint64_t{pass.inputs + pass.layer.width} * neural_rows * neural_weight_size)
        };
        arguments.append_range(std::views::indices(layer.targets) | std::views::transform([&](std::uint32_t target) {
            auto written = texture(target, made[target], scheduling_access_written);
            written.plane = last && grade ? target + 1U : 0U;
            return written;
        }));
        const auto read = std::views::concat(guides | std::views::take(layer.guides), held.pictures) | std::ranges::to<std::vector>();
        arguments.append_range(std::views::indices(pass.pictures) | std::views::transform([&](std::uint32_t picture) { return texture(neural_pictures + picture, read[picture]); }));
        plan.add({.function = "imaging_neural_pass",
                     .grid = {groups(content.extent[0], neural_group_width), groups(content.extent[1], neural_group_height), 1U},
                     .unit = scheduling_unit_groups,
                     .group = {neural_group_width, neural_group_height, 1U},
                     .cut = scheduling_axis_flags_all,
                     .weight = static_cast<float>(neural_columns(pass)) / 32.0F},
            std::move(arguments),
            {.records = {Record{pass}}, .constants = {constant(neural_constant_width, layer.width), constant(neural_constant_weighs, layer.weighs != 0U)}});
        return Evaluated{.pictures = made, .weights = held.weights + own.size()};
    };
    static_cast<void>(std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(layers.size())), Evaluated{}, evaluated));
    std::ranges::for_each(borrowed(network.grade, 1UZ), [&](const imaging_neural_grade& stated) {
        plan.output({.function = "imaging_bilateral_grid", .cut = scheduling_axis_flags_all},
            as_role(imaging_neural_role_graded, any),
            {.resources = {plan.required(imaging_neural_role_picture, any), cells}, .records = {Record{stated}}});
    });
    return plan;
}

}

// --- [INTERFACE]

extern "C" auto imaging_neural_plan(const imaging_neural_network* network, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return carried(*network, *request).transform([&] { return planned(*network, *request); }); }, storage, size, refusal);
}

}
