#include "layers.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "graphics/imaging/masks/selection.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::each_row;
using scheduling::Field_chain;
using scheduling::Handle;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr Layer_parameters ground_layer{
    .picture = {},
    .transmission = {},
    .mask = {},
    .blending = {.mode = blending_mode_code_normal, .space = blending_space_code_signal, .white = 1.0F, .grey = 0.0F, .latitude = 0.0F, .luminance = {}},
    .opacity = 1.0F,
    .alpha = pixel_alpha_composition_mode_code_src,
    .fields = 0U,
    .seed = 0U,
    .placed = 0U,
    .corner = 0.0F,
    .frame = {},
    .crop_middle = {},
    .crop_size = {}
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Chains {
    std::vector<Field_chain> chains;
    std::vector<std::uint32_t> starts;
    std::vector<std::byte> bytes{};

    explicit Chains(std::span<const void* const> fields)
        : chains{std::from_range, fields | std::views::transform([](const void* chain) static { return Field_chain::of(chain); })} {
        std::ranges::for_each(chains, [this](const Field_chain& chain) {
            constexpr auto alignment = 16UZ;
            starts.push_back(static_cast<std::uint32_t>(bytes.size()));
            bytes.append_range(chain.bytes);
            bytes.resize((bytes.size() + alignment - 1UZ) / alignment * alignment);
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICTURES]

auto numbers_of(const Layer_parameters& layer) -> std::array<std::uint64_t, 3> {
    static_assert(offsetof(Layer_parameters, transmission) == sizeof(metal_table_texture) && offsetof(Layer_parameters, mask) == 2U * sizeof(metal_table_texture));
    return {layer.picture.handle, layer.transmission.handle, layer.mask.handle};
}

auto handles_of(std::span<const Layer_parameters> layers, std::span<const Resource> pictures) -> std::vector<Handle> {
    const auto number = [layers](const auto& place) { return numbers_of(layers[std::get<0>(place)])[std::get<1>(place)]; };
    const auto bound = [&](const auto& place) {
        const auto [layer, lane] = place;
        return Handle{.record = 0U, .offset = layer * sizeof(Layer_parameters) + lane * sizeof(metal_table_texture), .texture = pictures[number(place) - 1U]};
    };
    return std::views::cartesian_product(std::views::indices(layers.size()), std::views::indices(3UZ))
           | std::views::filter([&](const auto& place) { return number(place) != 0U; })
           | std::views::transform(bound)
           | std::ranges::to<std::vector>();
}

// --- [REFUSALS]

auto carried(std::span<const Layer_parameters> layers, std::uint64_t pictures, const Chains& chains) -> std::expected<void, scheduling_refusal> {
    constexpr auto roles = 64U;
    const auto followed = std::ranges::fold_left(chains.chains | std::views::transform(&Field_chain::pictures), 0U, std::plus{});
    const auto rows = std::ranges::fold_left(std::views::indices(layers.size()), std::expected<void, scheduling_refusal>{}, [&](const auto& held, std::size_t at) {
        const auto row = static_cast<std::uint32_t>(at) + 1U;
        return held.and_then([&] { return within("layers.picture", layers[at].picture.handle, 1.0, pictures, row); }).and_then([&] {
            return within("layers.fields", layers[at].fields, 0.0, chains.chains.size(), row);
        });
    });
    return rows.and_then([&] { return within("layers", pictures + followed, 0.0, roles - imaging_layers_role_laid); });
}

// --- [PLANS]

auto planned(const imaging_layers& stack, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto layers = listed(stack.layers, stack.layer_count);
    const auto highest = [](const Layer_parameters& layer) static { return std::ranges::max(numbers_of(layer)); };
    const auto pictures = std::ranges::fold_left(layers | std::views::transform(highest), std::uint64_t{}, std::ranges::max);
    const Chains chains{listed(stack.fields, stack.field_count)};
    return carried(layers, pictures, chains).transform([&] {
        constexpr auto chains_record = 3UZ;
        Plan plan{request, imaging_layers_role_picture};
        auto role = std::uint32_t{imaging_layers_role_laid} + static_cast<std::uint32_t>(pictures);
        auto supplied = std::views::iota(std::uint32_t{imaging_layers_role_laid}, role)
                        | std::views::transform([&](std::uint32_t laid) { return plan.supplied(laid, plane(scheduling_format_any, 0U, 0U)); })
                        | std::ranges::to<std::vector>();
        supplied.push_back(plan.supplied(imaging_layers_role_ground, plane(scheduling_format_any, request.width, request.height)));
        std::vector<Layer_parameters> records(supplied.back() == Resource::none ? 0UZ : 1UZ, ground_layer);
        std::ranges::for_each(records, [&](Layer_parameters& ground) { ground.picture.handle = supplied.size(); });
        records.append_range(layers);
        std::ranges::for_each(records, [&](Layer_parameters& layer) { layer.fields = layer.fields == 0U ? 0U : chains.starts[layer.fields - 1U] + 1U; });
        auto handles = handles_of(records, supplied);
        std::ranges::for_each(std::views::zip(chains.chains, chains.starts), [&](const auto& row) {
            const auto& [chain, start] = row;
            handles.append_range(chain.handles(plan, role, chains_record, start));
            role += chain.pictures;
        });
        const scheduling_target target{
            .resource = std::to_underlying(plan.result(imaging_layers_role_picture, plane(scheduling_format_any, request.width, request.height))), .access = scheduling_access_written
        };
        const scheduling_draw draw{.vertex = "imaging_layer_corners", .targets = &target, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip};
        const scheduling_constant follow{.index = imaging_layer_constant_follow, .value = chains.bytes.empty() ? 0U : 1U, .type = scheduling_constant_type_bool};
        const std::array extent{request.width, request.height};
        std::vector<Record> read{Record{records}.read_by(scheduling_stage_vertex, scheduling_stage_main), Record{extent}.read_by(scheduling_stage_vertex, scheduling_stage_main)};
        read.append_range(std::views::repeat(Record{stack.canvas}, chains.bytes.empty() ? 0 : 1));
        read.append_range(std::views::repeat(Record{chains.bytes}, chains.bytes.empty() ? 0 : 1));
        plan.add({.function = "imaging_layer", .constants = &follow, .constant_count = 1U, .draw = &draw, .grid = {4U, static_cast<std::uint32_t>(records.size()), 1U}},
            {},
            {.records = std::move(read), .handles = std::move(handles)});
        return plan;
    });
}

}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto imaging_layers_plan(const imaging_layers* stack, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*stack, *request); }, storage, size, refusal);
}

#pragma clang assume_nonnull end
