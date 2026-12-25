#include "graphics/effects/simulation/simulation.hpp"

#include "graphics/effects/simulation/interface_digest.h"

using graphics::scheduling::Cause;
using graphics::scheduling::each;
using graphics::scheduling::Machine;
using graphics::scheduling::Outcome;
using graphics::scheduling::Pipelines;
using graphics::scheduling::required;
using graphics::simulation::borrowed;
using graphics::simulation::reported;
using graphics::simulation::valid;
using graphics::simulation::viewed;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_error_message_read(const simulation_error* _Nullable error) noexcept -> const char* { return error != nullptr ? error->message.c_str() : ""; }

auto simulation_error_destroy(const simulation_error* _Nullable error) noexcept -> void { delete error; }

auto simulation_library_interface_digest() noexcept -> uint64_t { return simulation_interface_digest; }

auto simulation_library_open(uint64_t interface_digest, void* device, const scheduling_pace* pace, const char* const* paths, size_t count, simulation_library** library, const simulation_error** error) noexcept
    -> simulation_status {
    return reported(error, [&] {
        const auto owner = borrowed<id<MTLDevice>>(device);
        const auto open = [&](std::unique_ptr<Pipelines> pipelines) {
            return each(viewed(paths, count), [&](const char* path) {
                NSError* cause = nil;
                const id<MTLLibrary> shaders = [owner newLibraryWithURL:[NSURL fileURLWithPath:@(path)] error:&cause];
                return required(shaders, cause, path, Cause::missing).transform([&](id<MTLLibrary> found) { pipelines->add(found); });
            }).and_then([&] { return Machine::open(std::move(pipelines)); });
        };
        return valid({
                         {interface_digest == simulation_interface_digest, "the caller was built against another version of simulation.h"},
                         {!(pace->command > 0.0F) || (pace->command <= 0.1F && pace->share >= 0.05F && pace->share <= 1.0F && pace->patience >= 0.1F && pace->patience <= 60.0F), "the pace leaves the limits of scheduling_pace"},
                     })
            .and_then([&] { return Pipelines::open(owner); })
            .and_then(open)
            .transform([&](std::unique_ptr<Machine> machine) { *library = new simulation_library{.machine = std::move(machine), .pace = *pace}; });
    });
}

auto simulation_library_usage_read(const simulation_library* library) noexcept -> simulation_usage {
    const auto usage = library->machine->usage();
    return {.longest = usage.longest, .seconds = usage.seconds};
}

auto simulation_library_destroy(simulation_library* _Nullable library) noexcept -> void { delete library; }
