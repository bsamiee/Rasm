#include "library.hpp"

#include "data/outcomes/borrowed.hpp"
#include "graphics/simulation/interface_digest.h"

using graphics::scheduling::Cause;
using graphics::scheduling::Opening;
using graphics::scheduling::Queue;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::viewed;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_interface_verify(uint64_t digest) noexcept -> scheduling_status { return digest == simulation_interface_digest ? scheduling_status_done : scheduling_status_unsupported; }

auto simulation_library_open(
    METAL_OBJECT(MTL4CommandQueue) queue, const scheduling_shaders* shaders, size_t count, const scheduling_opening* _Nullable opening, simulation_library** library, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        return required(static_cast<id<MTL4CommandQueue>>(queue), nil, "the solvers need a Metal 4 command queue", Cause::missing)
            .and_then([&](id<MTL4CommandQueue> held) { return Queue::open(held, Opening::of(data::outcomes::borrowed(opening), viewed(shaders, count), simulation_interface_digest)); })
            .transform([&](std::shared_ptr<Queue> opened) { *library = new simulation_library{.queue = std::move(opened)}; });
    });
}

auto simulation_library_usage_read(const simulation_library* library) noexcept -> scheduling_usage { return library->queue->usage(); }

auto simulation_library_destroy(simulation_library* _Nullable library) noexcept -> void { std::default_delete<simulation_library>{}(library); }
