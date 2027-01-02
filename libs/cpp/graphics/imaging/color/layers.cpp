#include "layers.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::constant;
using scheduling::each_row;
using scheduling::Field_view;
using scheduling::Handle;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICTURES]

constexpr auto numbers_of(const imaging_layer& layer) -> std::array<std::uint64_t, 3> {
    static_assert(offsetof(imaging_layer, transmission) == sizeof(shading_texture_table) && offsetof(imaging_layer, mask) == 2U * sizeof(shading_texture_table));
    return {layer.picture.handle, layer.transmission.handle, layer.mask.handle};
}

auto handles_of(const std::ranges::input_range auto& layers, std::span<const Resource> pictures) -> std::vector<Handle> {
    constexpr auto lanes = numbers_of({}).size();
    const auto bound = [&](std::size_t at, std::uint64_t handle) {
        const auto offset = at / lanes * sizeof(imaging_layer) + at % lanes * sizeof(shading_texture_table);
        return handle == 0U ? std::nullopt : std::optional{Handle{.offset = offset, .texture = pictures[handle]}};
    };
    return std::views::zip_transform(bound, std::views::iota(0UZ), layers | std::views::transform(numbers_of) | std::views::join) | std::views::join | std::ranges::to<std::vector>();
}

// --- [REFUSALS]

auto carried(std::span<const imaging_layer> layers, std::uint64_t pictures, std::span<const Field_view> chains) -> std::expected<void, scheduling_refusal> {
    const auto followed = std::ranges::fold_left(chains, std::uint64_t{}, [](std::uint64_t total, const Field_view& chain) static { return total + chain.header.pictures; });
    const auto drawable = [&](const imaging_layer& layer, std::uint32_t row) {
        return within("layers.picture", layer.picture.handle, 1.0, pictures, row).and_then([&] { return within("layers.fields", layer.fields, 0.0, chains.size(), row); });
    };
    return scheduling::every(each_row(layers, drawable),
        within("layers", static_cast<double>(pictures) + static_cast<double>(followed), 0.0, std::numeric_limits<std::uint64_t>::digits - imaging_layers_role_laid),
        each_row(chains, [](const Field_view& chain, std::uint32_t) static { return chain.fits(imaging_layers_role_laid); }));
}

// --- [PLANS]

auto planned(const imaging_layers& stack, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto layers = borrowed(stack.layers, stack.layer_count);
    const auto pictures = std::ranges::fold_left(layers | std::views::transform(numbers_of) | std::views::join, std::uint64_t{}, std::ranges::max);
    const auto chains = borrowed(stack.fields, stack.field_count) | std::views::transform(scheduling::fields_of) | std::ranges::to<std::vector>();
    return scheduling::every(scheduling::sized(request), carried(layers, pictures, chains)).transform([&] {
        Plan plan{request, imaging_layers_role_picture};
        auto role = std::uint32_t{imaging_layers_role_laid} + static_cast<std::uint32_t>(pictures);
        std::array<Resource, std::numeric_limits<std::uint64_t>::digits> supplied{};
        std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(pictures)),
            [&](std::uint32_t index) { supplied[index + 1U] = plan.supplied(imaging_layers_role_laid + index, plane(scheduling_format_any, 0U, 0U)); });
        const imaging_layer ground{
            .picture = {.handle = pictures + 1U},
            .blending = {.mode = shading_blend_mode_normal, .space = shading_blend_space_signal, .white = 1.0F},
            .opacity = 1.0F,
            .alpha = shading_blend_operator_source
        };
        supplied[ground.picture.handle] = plan.supplied(imaging_layers_role_ground);
        const auto records = std::views::concat(std::views::repeat(ground, std::size_t{supplied[ground.picture.handle] != Resource::none}), layers);
        auto handles = handles_of(records, supplied);
        Record fields{};
        std::vector<std::uint32_t> starts(chains.size() + 1UZ);
        const auto kinds = std::ranges::fold_left(chains, 0U, [](std::uint32_t held, const Field_view& chain) static { return held | chain.kinds().value; });
        std::ranges::for_each(std::views::zip(std::span{starts}.subspan(1UZ), chains), [&](auto&& row) {
            auto& [offset, chain] = row;
            const auto start = fields.bytes.size();
            offset = static_cast<std::uint32_t>(start + 1UZ);
            fields.bytes.append_range(chain.bytes);
            fields.bytes.resize(start + (chain.size() + field_alignment - 1UZ) / field_alignment * field_alignment);
            handles.append_range(chain.handles(plan, role, 3UZ, start));
            role += chain.header.pictures;
        });
        const auto placed = [&](imaging_layer layer) {
            layer.fields = starts[layer.fields];
            return layer;
        };
        const scheduling_target target{
            .resource = std::to_underlying(plan.result(imaging_layers_role_picture, plan.picture())), .access = stack.onto != 0U ? scheduling_access_updated : scheduling_access_written
        };
        const scheduling_draw draw{
            .vertex = "imaging_layer_corners", .targets = &target, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip, .comparison = scheduling_comparison_always
        };
        const std::array extent{request.width, request.height};
        const bool follows = !chains.empty();
        scheduling::Reads reads{.constants = {constant(imaging_layer_constant_follow, follows), constant(field_kinds_constant, kinds)}, .handles = std::move(handles)};
        reads.records.push_back(Record{records | std::views::transform(placed)}.read_by(scheduling_stage_vertex, scheduling_stage_main));
        reads.records.push_back(Record{extent}.read_by(scheduling_stage_vertex, scheduling_stage_main));
        reads.records.push_back(follows ? Record{stack.canvas} : Record{});
        reads.records.push_back(std::move(fields));
        plan.add({.function = "imaging_layer", .draw = &draw, .grid = {4U, static_cast<std::uint32_t>(records.size()), 1U}}, {}, reads);
        return plan;
    });
}

}

#pragma clang assume_nonnull end

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_layers, imaging_layers, stack)

}
