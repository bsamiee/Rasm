#include "plans.hpp"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstring>
#include <deque>
#include <format>
#include <functional>
#include <ranges>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/plan.hpp"
#include "kernel.hpp"
#include "raster.hpp"

#pragma clang assume_nonnull begin

using data::outcomes::each;
using graphics::scheduling::listed;

namespace graphics::emulation {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Pixel_format {
    Image_scalar scalar;
    std::uint32_t lanes;
};

struct Held {
    const Image* _Nullable image{};
    void* _Nullable buffer{};
};

struct View {
    Image_level level;
    Image image;
};

struct Storage {
    std::deque<Raster> rasters{};
    std::deque<std::vector<std::byte>> buffers{};
    std::vector<Held> held{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RESOURCES]

auto pixels_of(scheduling_format format) -> Pixel_format {
    switch (format) {
    case scheduling_format_r8_unorm:
        return {.scalar = Image_scalar::unorm8, .lanes = 1U};
    case scheduling_format_r16_unorm:
        return {.scalar = Image_scalar::unorm16, .lanes = 1U};
    case scheduling_format_r16_uint:
        return {.scalar = Image_scalar::uint16, .lanes = 1U};
    case scheduling_format_r16_float:
        return {.scalar = Image_scalar::float16, .lanes = 1U};
    case scheduling_format_r32_uint:
        return {.scalar = Image_scalar::uint32, .lanes = 1U};
    case scheduling_format_r32_float:
    case scheduling_format_depth32_float:
        return {.scalar = Image_scalar::float32, .lanes = 1U};
    case scheduling_format_rg16_float:
        return {.scalar = Image_scalar::float16, .lanes = 2U};
    case scheduling_format_rgba8_unorm:
        return {.scalar = Image_scalar::unorm8, .lanes = 4U};
    case scheduling_format_rg11b10_float:
    case scheduling_format_rgba16_float:
        return {.scalar = Image_scalar::float16, .lanes = 4U};
    case scheduling_format_rg32_uint:
        return {.scalar = Image_scalar::uint32, .lanes = 2U};
    case scheduling_format_rg32_float:
        return {.scalar = Image_scalar::float32, .lanes = 2U};
    case scheduling_format_rgba16_unorm:
        return {.scalar = Image_scalar::unorm16, .lanes = 4U};
    case scheduling_format_rgba32_uint:
        return {.scalar = Image_scalar::uint32, .lanes = 4U};
    case scheduling_format_any:
    case scheduling_format_rgba32_float:
        return {.scalar = Image_scalar::float32, .lanes = 4U};
    }
    return {.scalar = Image_scalar::float32, .lanes = 4U};
}

auto shape_of(const scheduling_resource& resource) -> Raster_shape {
    const auto [scalar, lanes] = pixels_of(resource.format);
    return {
        .scalar = scalar,
        .lanes = lanes,
        .width = resource.extent[0],
        .height = std::max(resource.extent[1], 1U),
        .depth = std::max(resource.extent[2], 1U),
        .levels = std::max(resource.levels, 1U),
        .volume = resource.kind == scheduling_resource_kind_volume
    };
}

auto stored(Storage& storage, const scheduling_resource& resource) -> Held {
    const auto buffer = [&] { return Held{.buffer = storage.buffers.emplace_back(resource.bytes).data()}; };
    const auto image = [&] { return Held{.image = &storage.rasters.emplace_back(shape_of(resource)).image()}; };
    return resource.kind == scheduling_resource_kind_buffer ? buffer() : image();
}

auto view_of(const Image& whole, const scheduling_argument& argument) -> View {
    const auto at = argument.level > 0U ? argument.level - 1U : 0U;
    auto level = listed(whole.level, whole.levels)[at];
#pragma clang unsafe_buffer_usage begin
    level.first = static_cast<std::byte*>(level.first) + (argument.plane > 0U ? argument.plane - 1U : 0U) * level.slice;
#pragma clang unsafe_buffer_usage end
    level.depth = argument.plane > 0U ? 1U : level.depth;
    return {.level = level, .image = {.levels = 1U, .lanes = whole.lanes, .scalar = whole.scalar}};
}

// --- [PASSES]

struct Pass_storage {
    Bindings bindings{};
    std::deque<View> views{};
    std::deque<std::vector<std::byte>> records{};

    auto bind(const scheduling_argument& argument, std::span<const Held> held) -> void {
        const auto resource = argument.resource > 0U ? held[argument.resource - 1U] : Held{};
        const auto viewed = [&](const Image& whole) -> const Image* {
            auto& view = views.emplace_back(view_of(whole, argument));
            view.image.level = &view.level;
            return &view.image;
        };
        const auto part = [&]()->const Image* _Nullable {
            const bool whole = resource.image == nullptr || (argument.level == 0U && argument.plane == 0U);
            return whole ? resource.image : viewed(*resource.image);
        };
        const auto copied = [&](std::size_t size) -> std::vector<std::byte>& { return records.emplace_back(size); };
        const auto address = [](void* _Nullable first, std::uint64_t offset) static->std::byte* _Nullable {
#pragma clang unsafe_buffer_usage begin
            return first != nullptr ? static_cast<std::byte*>(first) + offset : nullptr;
#pragma clang unsafe_buffer_usage end
        };
        const auto record = [&] {
            auto& held_record = copied(argument.size);
            std::ranges::copy(listed(static_cast<const std::byte*>(argument.bytes), argument.size), held_record.begin());
            bindings.buffers[argument.slot] = held_record.data();
        };
        const auto name = [&] {
            const Image* const image = part();
            std::memcpy(address(bindings.buffers[argument.slot], argument.offset), &image, sizeof(image));
        };
        const auto act = [&]() -> std::function<void()> {
            switch (argument.kind) {
            case scheduling_argument_kind_texture:
                return [&] { bindings.textures[argument.slot] = part(); };
            case scheduling_argument_kind_buffer:
                return [&] { bindings.buffers[argument.slot] = address(resource.buffer, argument.offset); };
            case scheduling_argument_kind_record:
                return record;
            case scheduling_argument_kind_handle:
                return name;
            case scheduling_argument_kind_memory:
                return [&] { bindings.memory[argument.slot] = argument.size; };
            }
            __builtin_verbose_trap("scheduling_argument_kind", "an argument is of no kind a case names");
        };
        act()();
    }
};

auto refusal_of(const scheduling_pass& pass, const Kernel* _Nullable kernel) -> std::string {
    return pass.draw != nullptr                              ? std::format("{} draws, which needs a GPU", pass.function)
           : pass.chain != nullptr || pass.linked_count > 0U ? std::format("{} is linked from parts, which needs a Metal compiler", pass.function)
           : kernel == nullptr                               ? std::format("{} is no kernel this library was built with", pass.function)
                                                             : std::string{};
}

auto formed(const scheduling_pass& pass, std::span<const Held> held, std::uint32_t workers) -> std::expected<void, std::string> {
    const auto* const kernel = kernel_named(pass.function);
    auto refusal = refusal_of(pass, kernel);
    const auto run_pass = [&]() -> std::expected<void, std::string> {
        Pass_storage storage{};
        auto& bindings = storage.bindings;
        const auto arguments = listed(pass.arguments, pass.argument_count);
        const auto named = [](const scheduling_argument& argument) static { return argument.kind == scheduling_argument_kind_handle; };
        std::ranges::for_each(arguments | std::views::filter(std::not_fn(named)), [&](const scheduling_argument& argument) { storage.bind(argument, held); });
        std::ranges::for_each(arguments | std::views::filter(named), [&](const scheduling_argument& argument) { storage.bind(argument, held); });
        std::ranges::for_each(listed(pass.constants, pass.constant_count), [&](const scheduling_constant& constant) { bindings.state(constant.index, constant.value); });
        std::ranges::copy(pass.group | std::views::transform([](std::uint32_t threads) static { return std::max(threads, 1U); }), bindings.group.begin());
        std::ranges::copy(pass.origin, bindings.origin.begin());
        const auto counted = [&] {
            std::array<std::uint32_t, 3U> grid{};
#pragma clang unsafe_buffer_usage begin
            std::memcpy(grid.data(), static_cast<const std::byte*>(held[pass.counted - 1U].buffer) + pass.counted_offset, sizeof(grid));
#pragma clang unsafe_buffer_usage end
            return grid;
        };
        const auto grid = pass.counted > 0U ? counted() : std::to_array(pass.grid);
        const bool groups = pass.unit != scheduling_unit_threads;
        std::ranges::transform(grid, bindings.group, bindings.grid.begin(), [groups](std::uint32_t count, std::uint32_t threads) { return groups ? count * threads : count; });
        return dispatch(*kernel, bindings, workers) ? std::expected<void, std::string>{}
                                                    : std::unexpected{std::format("{} ends some threads of a group while the others wait at its threadgroup_barrier", pass.function)};
    };
    return refusal.empty() ? run_pass() : std::unexpected{std::move(refusal)};
}

}

// --- [PLANS]

auto run(const scheduling_plan& plan, std::span<const Supplied> supplied, std::uint32_t workers) -> std::expected<void, std::string> {
    Storage storage{};
    const auto place = [&](const scheduling_resource& resource) -> std::expected<void, std::string> {
        const auto found = std::ranges::find(supplied, resource.role, &Supplied::role);
        const bool given = resource.role != 0U && found != supplied.end();
        const auto own = [&] { storage.held.push_back(given ? Held{.image = found->image, .buffer = found->buffer} : stored(storage, resource)); };
        const auto prepared = [&](const scheduling_plan& made) {
            std::vector<Supplied> known{std::from_range, supplied};
            own();
            known.push_back({.role = resource.role, .image = storage.held.back().image, .buffer = storage.held.back().buffer});
            return run(made, known, workers);
        };
        switch (resource.source) {
        case scheduling_source_scratch:
            return std::expected<void, std::string>{}.transform(own);
        case scheduling_source_caller:
        case scheduling_source_previous:
        case scheduling_source_next:
            return given ? std::expected<void, std::string>{}.transform(own) : std::unexpected{std::format("the plan reads role {}, which nothing supplies", resource.role)};
        case scheduling_source_prepared:
            return given || resource.made == nullptr ? std::expected<void, std::string>{}.transform(own) : prepared(*resource.made);
        }
        __builtin_verbose_trap("scheduling_source", "a resource comes from no source a case names");
    };
    return each(listed(plan.resources, plan.resource_count), place).and_then([&] {
        return each(listed(plan.passes, plan.pass_count), [&](const scheduling_pass& pass) { return formed(pass, storage.held, workers); });
    });
}

}

#pragma clang assume_nonnull end
