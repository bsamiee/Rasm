#include "plans.hxx"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <format>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/emulation/formats.hxx"
#include "graphics/emulation/image.hxx"
#include "graphics/emulation/kernel.hxx"
#include "graphics/emulation/raster.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using data::outcomes::each;

namespace graphics::scheduling {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Held {
    const emulation::Image* _Nullable image{};
    std::span<std::byte> buffer{};
};

struct View {
    std::vector<emulation::Image_level> levels;
    emulation::Image image;
};

struct Pass_storage {
    emulation::Bindings bindings{};
    std::deque<View> views{};
    std::deque<std::vector<std::byte>> records{};

    auto bind(const scheduling_argument& argument, std::span<const Held> held) -> bool {
        const auto resource = argument.resource > 0U ? held[argument.resource - 1U] : Held{};
        const auto viewed = [&](const emulation::Image& whole) -> std::optional<const emulation::Image&> {
            const auto plane = argument.plane > 0U ? std::optional<std::size_t>{argument.plane - 1U} : std::nullopt;
            auto& view = views.emplace_back(emulation::selected_levels(whole, argument.level > 0U ? argument.level - 1U : 0U, argument.level > 0U ? 1U : whole.levels, plane), whole);
            view.image.level = view.levels.data();
            view.image.levels = static_cast<std::uint32_t>(view.levels.size());
            return view.levels.empty() ? std::nullopt : std::optional<const emulation::Image&>{view.image};
        };
        const bool whole = resource.image == nullptr || (argument.level == 0U && argument.plane == 0U);
        const auto selected = whole ? borrowed(resource.image) : viewed(*resource.image);
        const auto* const image = selected ? &*selected : nullptr;
        switch (argument.kind) {
        case scheduling_argument_kind_texture:
            bindings.textures[argument.slot] = image;
            return whole || image != nullptr;
        case scheduling_argument_kind_buffer:
            bindings.buffers[argument.slot] = resource.buffer.empty() ? resource.buffer.data() : resource.buffer.subspan(argument.offset).data();
            return true;
        case scheduling_argument_kind_record: {
            auto& held_record = records.emplace_back(argument.size);
            std::ranges::copy(borrowed(static_cast<const std::byte*>(argument.bytes), argument.size), held_record.begin());
            bindings.buffers[argument.slot] = held_record.data();
            return true;
        }
        case scheduling_argument_kind_handle: {
            const std::array handle{image};
            const auto target = borrowed(static_cast<std::byte*>(bindings.buffers[argument.slot]), argument.offset + sizeof(handle));
            std::ranges::copy(std::as_bytes(std::span{handle}), target.subspan(argument.offset).begin());
            return whole || image != nullptr;
        }
        case scheduling_argument_kind_memory:
            bindings.memory[argument.slot] = argument.size;
            return true;
        }
        __builtin_verbose_trap("scheduling_argument_kind", "an argument is of no kind a case names");
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto formed(const scheduling_pass& pass, std::span<const Held> held, std::uint32_t workers) -> std::expected<void, Failure> {
    const auto run_pass = [&](const emulation::Kernel& executable) {
        Pass_storage storage{};
        auto& bindings = storage.bindings;
        const auto arguments = borrowed(pass.arguments, pass.argument_count);
        const auto named = [](const scheduling_argument& argument) static { return argument.kind == scheduling_argument_kind_handle; };
        const auto bind = [&](const scheduling_argument& argument) {
            return data::outcomes::require(storage.bind(argument, held), [&] { return failure(Cause::failed, std::format("{} names a mip level or plane outside its texture", pass.function)); });
        };
        std::ranges::for_each(borrowed(pass.constants, pass.constant_count), [&](const scheduling_constant& constant) { bindings.state(constant.index, constant.value); });
        bindings.origin = std::to_array(pass.origin);
        const auto counted = [&] {
            std::array<std::uint32_t, 3U> grid{};
            const auto source = held[pass.counted - 1U].buffer.subspan(pass.counted_offset, sizeof(grid));
            std::ranges::copy(source, std::as_writable_bytes(std::span{grid}).begin());
            return grid;
        };
        return each(std::views::concat(arguments | std::views::filter(std::not_fn(named)), arguments | std::views::filter(named)), bind).and_then([&] {
            const std::array stated{pass.group[0], std::max(pass.group[1], 1U), std::max(pass.group[2], 1U)};
            const auto size = dispatch_size(pass.unit, pass.counted > 0U ? counted() : std::to_array(pass.grid), pass.group[0] != 0U ? std::optional{stated} : std::nullopt, executable);
            bindings.grid = size.grid;
            bindings.group = size.group;
            return emulation::dispatch(executable, bindings, workers).transform_error([](std::string reason) static { return Failure{.cause = Cause::failed, .message = std::move(reason)}; });
        });
    };
    const auto kernel = emulation::kernel_named(pass.function);
    return pass.draw != nullptr                              ? failure(Cause::failed, std::format("{} draws, which needs a GPU", pass.function))
           : pass.chain != nullptr || pass.linked_count > 0U ? failure(Cause::failed, std::format("{} is linked from parts, which needs a Metal compiler", pass.function))
           : kernel                                          ? run_pass(*kernel)
                                                             : failure(Cause::failed, std::format("{} is no kernel this library was built with", pass.function));
}

}

// --- [SHAPES]

auto shape_of(const scheduling_resource& resource) -> emulation::Raster_shape {
    const auto [scalar, lanes] = emulation::layout_of(resource.format).value_or(emulation::Texel_layout{});
    return {
        .scalar = scalar,
        .volume = resource.kind == scheduling_resource_kind_volume,
        .lanes = lanes,
        .width = resource.extent[0],
        .height = std::max(resource.extent[1], 1U),
        .depth = std::max(resource.extent[2], 1U),
        .levels = std::max(resource.levels, 1U)
    };
}

// --- [PLANS]

auto run(const scheduling_plan& plan, std::span<const Supplied> supplied, std::uint32_t workers) -> std::expected<void, Failure> {
    std::deque<emulation::Raster> rasters;
    std::deque<std::vector<std::byte>> buffers;
    const auto resources = borrowed(plan.resources, plan.resource_count);
    const auto place = [&](const scheduling_resource& resource) -> std::expected<Held, Failure> {
        const bool required = resource.source == scheduling_source_caller || resource.source == scheduling_source_previous;
        const auto claimed = [&](const scheduling_resource& other) { return other.source == scheduling_source_caller && other.role == resource.role; };
        const bool available = resource.source == scheduling_source_next && std::ranges::none_of(resources, claimed);
        const auto given = required || available ? data::outcomes::find(supplied, resource.role, &Supplied::role) : std::nullopt;
        const auto missing = [&] { return failure(Cause::failed, std::format("the plan reads role {}, which nothing supplies", resource.role)); };
        return data::outcomes::require(!required || given, missing).transform([&] {
            return given                                              ? Held{.image = given->image, .buffer = borrowed(static_cast<std::byte*>(given->buffer), resource.bytes)}
                   : resource.kind == scheduling_resource_kind_buffer ? Held{.buffer = buffers.emplace_back(resource.bytes)}
                                                                      : Held{.image = &rasters.emplace_back(shape_of(resource)).image()};
        });
    };
    return data::outcomes::traverse(resources, place).and_then([&](const std::vector<Held>& held) {
        const auto output = [](const auto& row) static {
            const auto& [resource, made] = row;
            return Supplied{.role = resource.role, .image = made.image, .buffer = made.buffer.data()};
        };
        const auto prepare = [&](std::span<const scheduling_resource> outputs) {
            const auto places = std::span{held}.subspan(static_cast<std::size_t>(std::ranges::distance(resources.data(), outputs.data())), outputs.size());
            const auto given = std::views::concat(std::views::zip(outputs, places) | std::views::transform(output), supplied) | std::ranges::to<std::vector>();
            return each(borrowed(outputs.front().made), [&](const scheduling_plan& nested) { return run(nested, given, workers); });
        };
        return each(preparations_of(resources), prepare).and_then([&] {
            return each(borrowed(plan.passes, plan.pass_count), [&](const scheduling_pass& pass) { return formed(pass, held, workers); });
        });
    });
}

}

#pragma clang assume_nonnull end
