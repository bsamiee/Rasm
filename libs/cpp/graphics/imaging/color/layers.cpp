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
using scheduling::chain_of;
using scheduling::constant;
using scheduling::each_row;
using scheduling::Field_chain;
using scheduling::Handle;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr imaging_layer ground_layer{.blending = {.mode = shading_blend_mode_normal, .space = shading_blend_space_signal, .white = 1.0F}, .opacity = 1.0F, .alpha = shading_blend_operator_source};

// --- [TYPES] ---------------------------------------------------------------------------

struct Chains {
    std::vector<Field_chain> chains;
    std::vector<std::uint32_t> starts;
    std::vector<std::byte> bytes{};

    explicit Chains(std::span<const void* const> fields)
        : chains{std::from_range, fields | std::views::transform(chain_of)} {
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

constexpr auto numbers_of(const imaging_layer& layer) -> std::array<std::uint64_t, 3> {
    static_assert(offsetof(imaging_layer, transmission) == sizeof(shading_texture_table) && offsetof(imaging_layer, mask) == 2U * sizeof(shading_texture_table));
    return {layer.picture.handle, layer.transmission.handle, layer.mask.handle};
}

auto handles_of(std::span<const imaging_layer> layers, std::span<const Resource> pictures) -> std::vector<Handle> {
    constexpr auto lanes = numbers_of(ground_layer).size();
    const auto bound = [&](const auto& entry) {
        const auto& [index, handle] = entry;
        const auto at = static_cast<std::size_t>(index);
        return Handle{.record = 0U, .offset = at / lanes * sizeof(imaging_layer) + at % lanes * sizeof(shading_texture_table), .texture = pictures[handle - 1U]};
    };
    return layers
           | std::views::transform(numbers_of)
           | std::views::join
           | std::views::enumerate
           | std::views::filter([](const auto& entry) static {
                 const auto& [_, handle] = entry;
                 return handle != 0U;
             })
           | std::views::transform(bound)
           | std::ranges::to<std::vector>();
}

// --- [REFUSALS]

auto carried(std::span<const imaging_layer> layers, std::uint64_t pictures, const Chains& chains) -> std::expected<void, scheduling_refusal> {
    const auto followed = std::ranges::fold_left(chains.chains | std::views::transform(&Field_chain::pictures), std::uint64_t{}, std::plus{});
    const auto drawable = [&](const imaging_layer& layer, std::uint32_t row) {
        return within("layers.picture", layer.picture.handle, 1.0, pictures, row).and_then([&] { return within("layers.fields", layer.fields, 0.0, chains.chains.size(), row); });
    };
    return each_row(layers, drawable).and_then([&] {
        return within("layers", static_cast<double>(pictures) + static_cast<double>(followed), 0.0, std::numeric_limits<std::uint64_t>::digits - imaging_layers_role_laid);
    });
}

// --- [PLANS]

auto planned(const imaging_layers& stack, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto layers = borrowed(stack.layers, stack.layer_count);
    const auto highest = [](const imaging_layer& layer) static { return std::ranges::max(numbers_of(layer)); };
    const auto pictures = std::ranges::fold_left(layers | std::views::transform(highest), std::uint64_t{}, std::ranges::max);
    const Chains chains{borrowed(stack.fields, stack.field_count)};
    return carried(layers, pictures, chains).transform([&] {
        constexpr auto chains_record = 3UZ;
        Plan plan{request, imaging_layers_role_picture};
        auto role = std::uint32_t{imaging_layers_role_laid} + static_cast<std::uint32_t>(pictures);
        auto supplied = std::views::iota(std::uint32_t{imaging_layers_role_laid}, role)
                        | std::views::transform([&](std::uint32_t laid) { return plan.supplied(laid, plane(scheduling_format_any, 0U, 0U)); })
                        | std::ranges::to<std::vector>();
        supplied.push_back(plan.supplied(imaging_layers_role_ground));
        std::vector<imaging_layer> records(supplied.back() == Resource::none ? 0UZ : 1UZ, ground_layer);
        std::ranges::for_each(records, [&](imaging_layer& ground) { ground.picture.handle = supplied.size(); });
        records.append_range(layers);
        std::ranges::for_each(records, [&](imaging_layer& layer) { layer.fields = layer.fields == 0U ? 0U : chains.starts[layer.fields - 1U] + 1U; });
        auto handles = handles_of(records, supplied);
        std::ranges::for_each(std::views::zip(chains.chains, chains.starts), [&](const auto& row) {
            const auto& [chain, start] = row;
            handles.append_range(chain.handles(plan, role, chains_record, start));
            role += chain.pictures;
        });
        const scheduling_target target{
            .resource = std::to_underlying(plan.result(imaging_layers_role_picture, plan.picture(scheduling_format_any))),
            .access = stack.onto != 0U ? scheduling_access_updated : scheduling_access_written
        };
        const scheduling_draw draw{
            .vertex = "imaging_layer_corners", .targets = &target, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip, .comparison = scheduling_comparison_always
        };
        const std::array extent{request.width, request.height};
        std::vector<Record> read{Record{records}.read_by(scheduling_stage_vertex, scheduling_stage_main), Record{extent}.read_by(scheduling_stage_vertex, scheduling_stage_main)};
        const bool follows = !chains.bytes.empty();
        std::ranges::for_each(borrowed(follows ? &chains.bytes : nullptr), [&](const auto& bytes) {
            read.emplace_back(stack.canvas);
            read.emplace_back(bytes);
        });
        const auto kinds = std::ranges::fold_left(chains.chains, 0U, [](std::uint32_t held, const Field_chain& chain) static { return held | chain.kinds.value; });
        plan.add({.function = "imaging_layer", .draw = &draw, .grid = {4U, static_cast<std::uint32_t>(records.size()), 1U}},
            {},
            {.records = std::move(read), .constants = {constant(imaging_layer_constant_follow, follows), constant(field_kinds_constant, kinds)}, .handles = std::move(handles)});
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_layers_plan(const imaging_layers* stack, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*stack, *request); }, storage, size, refusal);
}

}

#pragma clang assume_nonnull end
