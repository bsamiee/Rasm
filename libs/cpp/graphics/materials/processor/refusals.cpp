#include <Metal/Metal.h>

#include <concepts>
#include <expected>
#include <format>
#include <string_view>

#include "data/outcomes/borrowed.hpp"
#include "graphics/materials/baking/bake.hpp"
#include "graphics/materials/records.hpp"
#include "graphics/materials/scene.h"

#pragma clang assume_nonnull begin

using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Untold {};

// --- [VALUES] --------------------------------------------------------------------------

constexpr Untold error{};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Result>
auto refused(std::string_view, Untold) -> Result {
    return Result();
}

template <std::same_as<material_status> Result>
auto refused(std::string_view operation, const material_error* _Nullable* _Nullable told) -> Result {
    return graphics::materials::answered(data::outcomes::borrowed(told), std::expected<void, Failure>{failure(Cause::unsupported, std::format("{} needs a GPU", operation))});
}

}

// --- [SCENES]

#define MATERIAL_REFUSAL(name, result, parameters, ...) \
    auto material_##name parameters noexcept -> result { return refused<result>(#name, error); }

MATERIAL_SCENE_OPERATIONS(MATERIAL_REFUSAL)

#undef MATERIAL_REFUSAL

// --- [COMMAND_BUFFERS]

auto material_bake::record(const material_window&, id<MTLCommandBuffer>) -> std::expected<void, Failure> { return failure(Cause::unsupported, "a window written into a command buffer needs a GPU"); }

#pragma clang assume_nonnull end
