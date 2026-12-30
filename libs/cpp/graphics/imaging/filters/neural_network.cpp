#include "neural_network.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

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

struct Evaluation {
    std::array<Resource, imaging_neural_pictures> pictures{};
    std::span<const float> weights;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto shaped(std::span<const imaging_neural_layer> layers, std::uint32_t index) -> std::expected<imaging_neural_pass, scheduling_refusal> {
    const auto& layer = layers[index];
    const auto before = index == 0U ? 0U : layers[index - 1U].targets;
    const auto row = index + 1U;
    const bool weighs = layer.weighs != 0U;
    const auto width = layer.width <= 32U ? 32U : 64U;
    return every(entry_within_limits<&imaging_neural_network::layers>(layer, row),
        within("layers.width", layer.width, width, width, row),
        within("layers.targets", layer.targets, 1U, weighs ? 1U : std::min(std::uint32_t{imaging_neural_pictures}, width / 4U), row),
        within("layers.guides", layer.guides, before == 0U ? 1U : 0U, imaging_neural_pictures - before, row),
        within("layers.side", layer.side, layer.side | 1U, weighs ? std::sqrt(width) : 9.0, row))
        .and_then([&] {
            const auto pass = imaging_neural_pass_after(before, layer);
            return within("layers.guides", pass.inputs, width, imaging_neural_inputs, row).transform([&] { return pass; });
        });
}

auto gridded(const imaging_neural_grade& grade, std::uint32_t slices, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    return every(supplies(request, imaging_neural_role_picture, "picture"),
        within("layers.targets", slices, std::max(4U, (slices + 1U) / 2U * 2U), imaging_neural_pictures),
        within("grade.range", std::abs(double{grade.range.y} - double{grade.range.x}), least_normal, greatest_finite),
        entry_within_limits<&imaging_neural_network::grade>(grade, 0U));
}

// --- [LAYERS]

auto kept_weights(Plan& plan, const imaging_neural_pass& pass, std::span<const float> weights, std::uint32_t role) -> Resource {
    const auto numbers = (imaging_neural_row_weights(pass) + pass.layer.hidden + 1U) * pass.layer.width;
    const auto content = scheduling::buffer(std::uint64_t{numbers} * imaging_neural_weight_size);
    return plan.prepared(role, content, [&](Plan& made) {
        const auto stored = made.result(role, content);
        made.update(
            {.function = "imaging_neural_weights", .grid = {static_cast<std::uint32_t>(weights.size()), 1U, 1U}}, stored, {.records = {Record{weights}, Record{pass}}}, scheduling_access_written);
        return stored;
    });
}

auto evaluated(const scheduling_request& request, std::span<const imaging_neural_pass> passes, std::span<const float> weights, std::optional<const imaging_neural_grade&> grade, std::uint32_t inputs)
    -> Plan {
    Plan plan{request, grade ? imaging_neural_role_graded : imaging_neural_role_target};
    const auto any = plan.picture();
    const auto content = grade ? plane(scheduling_format_rgba16_float, grade->across, grade->down) : plan.picture(scheduling_format_rgba16_float);
    const auto cells = grade ? plan.scratch(scheduling::planes(content.format, grade->across, grade->down, passes.back().layer.targets)) : Resource::none;
    std::array<Resource, imaging_neural_pictures> guides{};
    std::ranges::transform(std::views::indices(inputs), guides.begin(), [&](std::uint32_t guide) { return plan.required(imaging_neural_role_guide + guide, plane(scheduling_format_any, 0U, 0U)); });
    const auto groups = [](std::uint32_t pixels, std::uint32_t threads) static { return (pixels + threads - 1U) / threads; };
    const auto evaluate = [&](const Evaluation& held, std::uint32_t index) {
        const auto& pass = passes[index];
        const auto& layer = pass.layer;
        const bool last = index + 1U == passes.size();
        const auto own = held.weights.first(imaging_neural_weight_count(pass));
        Evaluation made{.weights = held.weights.subspan(own.size())};
        const auto targets = std::views::indices(layer.targets);
        std::ranges::transform(targets, made.pictures.begin(), [&](std::uint32_t target) {
            return !last ? plan.scratch(content) : grade ? cells : plan.result(imaging_neural_role_target + target, any);
        });
        std::vector arguments{
            storage(1U, kept_weights(plan, pass, own, imaging_neural_role_weights + index)),
            memory(0U, std::uint64_t{pass.inputs + pass.layer.width} * imaging_neural_rows * imaging_neural_weight_size)
        };
        arguments.append_range(targets | std::views::transform([&](std::uint32_t target) {
            auto written = texture(target, made.pictures[target], scheduling_access_written);
            written.plane = last && grade ? target + 1U : 0U;
            return written;
        }));
        const auto reads = std::views::concat(std::span{guides}.first(layer.guides), std::span{held.pictures}.first(pass.pictures - layer.guides));
        arguments.append_range(
            std::views::zip_transform([](std::uint32_t slot, Resource picture) static { return texture(slot, picture); }, std::views::iota(std::uint32_t{imaging_neural_pictures}), reads));
        plan.add({.function = "imaging_neural_pass",
                     .grid = {groups(content.extent[0], imaging_neural_group_width), groups(content.extent[1], imaging_neural_group_height), 1U},
                     .unit = scheduling_unit_groups,
                     .group = {imaging_neural_group_width, imaging_neural_group_height, 1U},
                     .cut = scheduling_axis_flags_all,
                     .weight = static_cast<float>(imaging_neural_columns(pass)) / 32.0F},
            std::move(arguments),
            {.records = {Record{pass}}, .constants = {constant(imaging_neural_constant_width, layer.width), constant(imaging_neural_constant_weighs, layer.weighs != 0U)}});
        return made;
    };
    const auto result = std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(passes.size())), Evaluation{.weights = weights}, evaluate);
    std::ranges::for_each(grade, [&](const imaging_neural_grade& stated) {
        plan.output({.function = "imaging_bilateral_grid", .cut = scheduling_axis_flags_all},
            as_role(imaging_neural_role_graded, any),
            {.resources = {plan.required(imaging_neural_role_picture, any), result.pictures.front()}, .records = {Record{stated}}});
    });
    return plan;
}

auto planned(const imaging_neural_network& network, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr double most_layers = std::numeric_limits<std::uint64_t>::digits - imaging_neural_role_weights;
    const auto layers = borrowed(network.layers, network.layer_count);
    const auto grade = borrowed(network.grade);
    const auto weights = borrowed(network.weights, network.weight_count);
    const auto passes = [&] {
        const auto indices = std::views::indices(static_cast<std::uint32_t>(layers.size()));
        return data::outcomes::traverse(indices, [&](std::uint32_t index) { return shaped(layers, index); });
    };
    return every(sized(request), within("layer_count", network.layer_count, 1.0, most_layers)).and_then(passes).and_then([&](std::span<const imaging_neural_pass> rows) {
        const auto guides = std::ranges::max(layers | std::views::transform(&imaging_neural_layer::guides));
        const auto input = [&](std::uint32_t guide, std::uint32_t row) { return supplies(request, imaging_neural_role_guide + guide, "guides", true, row); };
        return each_row(std::views::indices(guides), input)
            .and_then([&] {
                const auto stated = std::ranges::fold_left(rows | std::views::transform(imaging_neural_weight_count), 0UZ, std::plus{});
                const auto known = std::ranges::find_if_not(weights, [](float weight) static { return std::isfinite(weight); }) - weights.begin();
                return every(within("weight_count", network.weight_count, stated, stated), within("weights", known, stated, stated));
            })
            .and_then([&] { return data::outcomes::each(grade, [&](const imaging_neural_grade& grid) { return gridded(grid, layers.back().targets, request); }); })
            .transform([&] { return evaluated(request, rows, weights, grade, guides); });
    });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_neural, imaging_neural_network, network)

}
