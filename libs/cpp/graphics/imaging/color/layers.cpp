#include "layers.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/masks/selection.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::Field_chain;
using scheduling::Handle;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

struct Named_picture {
    std::uint32_t imaging_laid_layer::* number;
    std::size_t offset;
};

constexpr std::array named_pictures{
    Named_picture{.number = &imaging_laid_layer::picture, .offset = offsetof(Layer_parameters, picture)},
    Named_picture{.number = &imaging_laid_layer::transmission, .offset = offsetof(Layer_parameters, transmission)},
    Named_picture{.number = &imaging_laid_layer::mask, .offset = offsetof(Layer_parameters, mask)}
};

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

// --- [REFUSALS]

auto carried(std::span<const imaging_laid_layer> layers, std::uint32_t pictures, const Chains& chains) -> std::expected<void, scheduling_refusal> {
    constexpr auto roles = 64U;
    const auto followed = std::ranges::fold_left(chains.chains | std::views::transform(&Field_chain::pictures), 0U, std::plus{});
    const auto rows = std::ranges::fold_left(std::views::indices(layers.size()), std::expected<void, scheduling_refusal>{}, [&](const auto& held, std::size_t at) {
        const auto row = static_cast<std::uint32_t>(at) + 1U;
        return held.and_then([&] { return within("layers.picture", layers[at].picture, 1.0, pictures, row); }).and_then([&] {
            return within("layers.fields", layers[at].fields, 0.0, static_cast<double>(chains.chains.size()), row);
        });
    });
    return rows.and_then([&] { return within("layers", pictures + followed, 0.0, roles - imaging_layers_role_laid); });
}

// --- [PLANS]

auto planned(const imaging_layers& stack, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto layers = listed(stack.layers, stack.layer_count);
    const auto highest = [&](std::uint32_t held, const Named_picture& named) {
        return std::ranges::fold_left(layers | std::views::transform([&](const imaging_laid_layer& layer) { return layer.*named.number; }), held, std::ranges::max);
    };
    const auto pictures = std::ranges::fold_left(named_pictures, 0U, highest);
    const Chains chains{listed(stack.fields, stack.field_count)};
    return carried(layers, pictures, chains).transform([&] {
        constexpr auto layers_record = 0UZ;
        constexpr auto chains_record = 3UZ;
        Plan plan{request, imaging_layers_role_picture};
        const auto supplied = std::views::indices(pictures)
                              | std::views::transform([&](std::uint32_t at) { return plan.supplied(imaging_layers_role_laid + at, plane(scheduling_format_any, 0U, 0U)); })
                              | std::ranges::to<std::vector>();
        const auto ground = plan.supplied(imaging_layers_role_ground, plane(scheduling_format_any, request.width, request.height));
        std::vector<Layer_parameters> records(ground == Resource::none ? 0UZ : 1UZ, ground_layer);
        std::vector<Handle> handles(records.size(), Handle{.record = layers_record, .offset = offsetof(Layer_parameters, picture), .texture = ground});
        std::ranges::for_each(layers, [&](const imaging_laid_layer& laid) {
            auto layer = laid.layer;
            layer.fields = laid.fields == 0U ? 0U : chains.starts[laid.fields - 1U] + 1U;
            const auto is_named = [&](const Named_picture& named) { return laid.*named.number != 0U; };
            std::ranges::transform(named_pictures | std::views::filter(is_named), std::back_inserter(handles), [&](const Named_picture& named) {
                return Handle{.record = layers_record, .offset = records.size() * sizeof(Layer_parameters) + named.offset, .texture = supplied[laid.*named.number - 1U]};
            });
            records.push_back(layer);
        });
        auto role = imaging_layers_role_laid + pictures;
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
