#include "library.hpp"

#include <filesystem>

#include "data/outcomes/traversal.hpp"
#include "graphics/simulation/interface_digest.h"

using data::outcomes::each;
using graphics::scheduling::Cause;
using graphics::scheduling::Machine;
using graphics::scheduling::Pipelines;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::viewed;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_interface_verify(uint64_t digest) noexcept -> scheduling_status { return digest == simulation_interface_digest ? scheduling_status_done : scheduling_status_unsupported; }

auto simulation_library_open(METAL_OBJECT(MTL4CommandQueue) queue, const scheduling_shaders* shaders, size_t count, const char* _Nullable archives, simulation_library** library, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        const auto open = [&](std::unique_ptr<Pipelines> pipelines) {
            return each(viewed(shaders, count), [&](const scheduling_shaders& source) {
                return source.path != nullptr ? pipelines->add([NSURL fileURLWithFileSystemRepresentation:std::filesystem::path{source.path}.c_str() isDirectory:NO relativeToURL:nil])
                                              : pipelines->add(viewed(static_cast<const std::byte*>(source.bytes), source.size));
            }).and_then([&] { return Machine::open(std::move(pipelines)); });
        };
        return required(static_cast<id<MTL4CommandQueue>>(queue), nil, "the solvers need a Metal 4 command queue", Cause::missing).and_then([&](id<MTL4CommandQueue> held) {
            return Pipelines::open(held.device, archives != nullptr ? std::filesystem::path{archives} : std::filesystem::path{}, simulation_interface_digest)
                .and_then(open)
                .transform([&](std::unique_ptr<Machine> machine) { *library = std::make_unique<simulation_library>(simulation_library{.machine = std::move(machine), .queue = held}).release(); });
        });
    });
}

auto simulation_library_usage_read(const simulation_library* library) noexcept -> scheduling_usage {
    const auto [longest, seconds, peak] = library->machine->usage();
    return {.longest = longest, .seconds = seconds, .peak = peak};
}

auto simulation_library_destroy(simulation_library* _Nullable library) noexcept -> void { std::default_delete<simulation_library>{}(library); }
