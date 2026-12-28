#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"
#include "library.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct simulation_error {
    simulation_status status;
    std::string message;
};

namespace graphics::simulation {

struct Combustion_spectrum {
    std::vector<std::byte> parameters;
    id<MTLTexture> lookup;
};

struct Spectrum_cache {
    std::mutex mutex;
    std::optional<Combustion_spectrum> spectrum;
};

}

struct simulation_library {
    std::shared_ptr<graphics::scheduling::Machine> machine;
    id<MTL4CommandQueue> queue;
    scheduling_pace pace;
    std::shared_ptr<graphics::simulation::Spectrum_cache> spectra{std::make_shared<graphics::simulation::Spectrum_cache>()};

    auto device() const -> id<MTLDevice> { return machine->device(); }

    auto schedule() const -> graphics::scheduling::Schedule { return {*machine, queue, pace}; }
};

namespace graphics::simulation {

using scheduling::Rule;
using scheduling::valid;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BOUNDARY]

template <typename Object = id<MTLTexture>>
inline constexpr auto borrowed = [](void* _Nullable object) static { return (__bridge Object)object; };

template <std::invocable Operation>
auto reported(std::optional<const simulation_error* _Nullable&> error, Operation operation) noexcept -> simulation_status {
    constexpr std::array statuses{
        simulation_status_done,
        simulation_status_failed,
        simulation_status_invalid,
        simulation_status_missing,
        simulation_status_unsupported,
        simulation_status_out_of_memory,
        simulation_status_stalled,
        simulation_status_diverged
    };
    return scheduling::answered(error, scheduling::contain(std::move(operation)), statuses);
}

constexpr auto within(std::uint32_t count, std::uint32_t most) -> bool { return count > 0U && count <= most; }

// --- [MEMORY]

inline auto furnished(id<MTLDevice> device, id<MTLTexture> _Nullable __strong& held, bool needed, const scheduling::Shape& shape) -> std::expected<void, scheduling::Failure> {
    return needed && held == nil ? scheduling::texture(device, shape).transform([&](id<MTLTexture> made) { held = made; }) : std::expected<void, scheduling::Failure>{};
}

template <std::size_t Count>
auto textures(id<MTLDevice> device, const std::array<scheduling::Shape, Count>& wanted) -> std::expected<std::array<id<MTLTexture>, Count>, scheduling::Failure> {
    std::array<id<MTLTexture>, Count> made{};
    const auto filled = [&](std::size_t at) { return scheduling::texture(device, wanted[at]).transform([&](id<MTLTexture> texture) { made[at] = texture; }); };
    return scheduling::each(std::views::indices(Count), filled).transform([&] { return made; });
}

}

#pragma clang assume_nonnull end
