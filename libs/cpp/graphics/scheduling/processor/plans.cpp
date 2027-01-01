#include "plans.hxx"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <format>
#include <functional>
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
    std::array<std::vector<std::byte>, emulation::Bindings::buffer_slots> records{};

    auto bind(const scheduling_argument& argument, std::span<const Held> held) -> bool {
        const auto resource = argument.resource == 0U ? Held{} : data::outcomes::at(held, argument.resource - 1U).value_or(Held{});
        const auto viewed = [&](const emulation::Image& whole) -> std::optional<const emulation::Image&> {
            const auto plane = argument.plane > 0U ? std::optional<std::size_t>{argument.plane - 1U} : std::nullopt;
            auto& view = views.emplace_back(emulation::selected_levels(whole, argument.level > 0U ? argument.level - 1U : 0U, argument.level > 0U ? 1U : whole.levels, plane), whole);
            view.image.level = view.levels.data();
            view.image.levels = static_cast<std::uint32_t>(view.levels.size());
            return view.levels.empty() ? std::nullopt : std::optional<const emulation::Image&>{view.image};
        };
        const auto place = [&](auto& slots, auto store) {
            const auto slot = data::outcomes::at(std::span{slots}, argument.slot);
            return slot && store(*slot);
        };
        const auto place_image = [&](auto& slots, auto store) {
            return place(slots, [&](auto& slot) {
                const bool whole = resource.image == nullptr || (argument.level == 0U && argument.plane == 0U);
                const auto selected = whole ? borrowed(resource.image) : viewed(*resource.image);
                return (argument.resource == 0U || selected) && store(slot, selected ? &*selected : nullptr);
            });
        };
        switch (argument.kind) {
        case scheduling_argument_kind_texture:
            return place_image(bindings.textures, [](auto& texture, auto image) static {
                texture = image;
                return true;
            });
        case scheduling_argument_kind_buffer:
            return place(bindings.buffers, [&](auto& buffer) {
                buffer = argument.offset < resource.buffer.size() ? resource.buffer.subspan(argument.offset).data() : nullptr;
                return argument.resource == 0U || buffer != nullptr;
            });
        case scheduling_argument_kind_record:
            return place(bindings.buffers, [&](auto& buffer) {
                auto& record = records[argument.slot];
                record.assign_range(borrowed(static_cast<const std::byte*>(argument.bytes), argument.size));
                buffer = record.data();
                return record.size() == argument.size;
            });
        case scheduling_argument_kind_handle:
            return place_image(records, [&](std::span<std::byte> target, auto image) {
                const std::array handle{image};
                const bool fits = argument.offset <= target.size() && sizeof(handle) <= target.size() - argument.offset;
                const auto destination = fits ? target.subspan(argument.offset, sizeof(handle)) : std::span<std::byte>{};
                std::ranges::copy(std::as_bytes(std::span{handle}).first(destination.size()), destination.begin());
                return !destination.empty();
            });
        case scheduling_argument_kind_memory:
            return place(bindings.memory, [&](std::size_t& bytes) {
                bytes = argument.size;
                return true;
            });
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
            return data::outcomes::require(storage.bind(argument, held), [&] { return failure(Cause::invalid, std::format("{} cannot bind slot {}", pass.function, argument.slot)); });
        };
        const auto constants = borrowed(pass.constants, pass.constant_count);
        const auto available = [&](const scheduling_constant& constant) { return constant.index < bindings.constants.size(); };
        bindings.origin = std::to_array(pass.origin);
        const auto count = pass.counted == 0U ? std::nullopt : data::outcomes::at(held, pass.counted - 1U);
        const auto dispatch = [&] {
            std::ranges::for_each(constants, [&](const scheduling_constant& constant) { bindings.state(constant.index, constant.value); });
            auto grid = std::to_array(pass.grid);
            std::ranges::for_each(count, [&](const Held& counter) { std::ranges::copy(counter.buffer.subspan(pass.counted_offset, sizeof(grid)), std::as_writable_bytes(std::span{grid}).begin()); });
            const std::array stated{pass.group[0], std::max(pass.group[1], 1U), std::max(pass.group[2], 1U)};
            const auto size = dispatch_size(pass.unit, grid, pass.group[0] != 0U ? std::optional{stated} : std::nullopt, executable);
            bindings.grid = size.grid;
            bindings.group = size.group;
            return emulation::dispatch(executable, bindings, workers).transform_error([](std::string reason) static { return Failure{.cause = Cause::failed, .message = std::move(reason)}; });
        };
        return valid({{.holds = constants.size() == pass.constant_count && std::ranges::all_of(constants, available), .reason = "the processor cannot bind the stated constants"},
                         {.holds = arguments.size() == pass.argument_count, .reason = "the pass lacks its arguments"},
                         {.holds = pass.counted == 0U || (count && pass.counted_offset <= count->buffer.size() && sizeof(pass.grid) <= count->buffer.size() - pass.counted_offset),
                             .reason = "the indirect grid falls outside its buffer"}})
            .and_then([&] { return each(std::views::concat(arguments | std::views::filter(std::not_fn(named)), arguments | std::views::filter(named)), bind); })
            .and_then(dispatch);
    };
    const auto kernel = emulation::kernel_named(pass.function);
    return pass.draw != nullptr                              ? failure(Cause::failed, std::format("{} draws, which needs a GPU", pass.function))
           : pass.chain != nullptr || pass.linked_count > 0U ? failure(Cause::failed, std::format("{} is linked from parts, which needs a Metal compiler", pass.function))
           : kernel                                          ? run_pass(*kernel)
                                                             : failure(Cause::failed, std::format("{} is no kernel this library was built with", pass.function));
}

}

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
        const auto output = [&](std::size_t index) { return Supplied{.role = resources[index].role, .image = held[index].image, .buffer = held[index].buffer.data()}; };
        const auto prepare = [&](const Preparation& group) {
            return required(group.child, "a prepared resource has no child plan", Cause::invalid).and_then([&](const scheduling_plan* child) {
                const auto given = std::views::concat(group.places | std::views::transform(output), supplied) | std::ranges::to<std::vector>();
                return run(*child, given, workers);
            });
        };
        return each(preparations_of(resources), prepare).and_then([&] {
            return each(borrowed(plan.passes, plan.pass_count), [&](const scheduling_pass& pass) { return formed(pass, held, workers); });
        });
    });
}

}

#pragma clang assume_nonnull end
