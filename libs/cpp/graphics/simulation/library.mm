#include "library.hpp"

#include "graphics/simulation/interface_digest.h"

using graphics::scheduling::Cause;
using graphics::scheduling::Executor;
using graphics::scheduling::Queue;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::viewed;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_interface_verify(uint64_t digest) noexcept -> scheduling_status { return digest == simulation_interface_digest ? scheduling_status_done : scheduling_status_unsupported; }

auto simulation_library_open(METAL_OBJECT(MTL4CommandQueue) queue,
    const scheduling_shaders* shaders,
    size_t count,
    const char* _Nullable archives,
    scheduling_memory memory,
    simulation_library** library,
    void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return required(static_cast<id<MTL4CommandQueue>>(queue), nil, "the solvers need a Metal 4 command queue", Cause::missing)
            .and_then([&](id<MTL4CommandQueue> held) {
                return Queue::open(held, {.shaders = viewed(shaders, count), .archives = archives != nullptr ? archives : "", .layout = simulation_interface_digest, .memory = memory});
            })
            .transform([&](std::shared_ptr<Queue> opened) { *library = new simulation_library{.executor = Executor{std::move(opened)}}; });
    });
}

auto simulation_library_usage_read(const simulation_library* library) noexcept -> scheduling_usage { return library->queue().usage(); }

auto simulation_library_destroy(simulation_library* _Nullable library) noexcept -> void { std::default_delete<simulation_library>{}(library); }
