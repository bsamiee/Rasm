#include "graphics/effects/simulation/simulation.hpp"

#include <filesystem>

#include "graphics/effects/simulation/interface_digest.h"

using graphics::scheduling::Cause;
using graphics::scheduling::each;
using graphics::scheduling::Machine;
using graphics::scheduling::Pipelines;
using graphics::scheduling::required;
using graphics::scheduling::target_of;
using graphics::simulation::borrowed;
using graphics::simulation::reported;
using graphics::simulation::valid;
using graphics::simulation::viewed;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_error_message_read(const simulation_error* _Nullable error) noexcept -> const char* { return error != nullptr ? error->message.c_str() : ""; }

auto simulation_error_destroy(const simulation_error* _Nullable error) noexcept -> void { std::default_delete<const simulation_error>{}(error); }

auto simulation_library_interface_digest() noexcept -> uint64_t { return simulation_interface_digest; }

auto simulation_library_open(
    uint64_t interface_digest, void* device, const scheduling_pace* pace, const simulation_shaders* shaders, size_t count, simulation_library** library, const simulation_error** error) noexcept
    -> simulation_status {
    return reported(target_of(error), [&] {
        const auto open = [&](std::unique_ptr<Pipelines> pipelines) {
            return each(viewed(shaders, count), [&](const simulation_shaders& source) {
                return source.path != nullptr ? pipelines->add([NSURL fileURLWithFileSystemRepresentation:std::filesystem::path{source.path}.c_str() isDirectory:NO relativeToURL:nil])
                                              : pipelines->add(viewed(static_cast<const std::byte*>(source.bytes), source.size));
            }).and_then([&] { return Machine::open(std::move(pipelines)); });
        };
        const auto queued = [&](std::unique_ptr<Machine> machine) {
            return required<id<MTL4CommandQueue>>([machine->device() newMTL4CommandQueue], nil, "command memory ran out", Cause::out_of_memory).transform([&](id<MTL4CommandQueue> queue) {
                *library = std::make_unique<simulation_library>(simulation_library{.machine = std::move(machine), .queue = queue, .pace = *pace}).release();
            });
        };
        return valid({{.holds = interface_digest == simulation_interface_digest, .reason = "the caller was built against other versions of simulation.h and its records"}})
            .and_then([&] { return Pipelines::open(borrowed<id<MTLDevice>>(device), {}, simulation_interface_digest); })
            .and_then(open)
            .and_then(queued);
    });
}

auto simulation_library_usage_read(const simulation_library* library) noexcept -> simulation_usage {
    const auto usage = library->machine->usage();
    return {.longest = usage.longest, .seconds = usage.seconds, .peak = usage.peak};
}

auto simulation_library_destroy(simulation_library* _Nullable library) noexcept -> void { std::default_delete<simulation_library>{}(library); }
