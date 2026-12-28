#include <expected>
#include <format>
#include <string_view>

#include "data/outcomes/borrowed.hxx"
#include "graphics/materials/records.hxx"
#include "graphics/materials/scene.h"
#include "graphics/scheduling/outcome.hxx"

#pragma clang assume_nonnull begin

using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto refused(std::string_view operation, const material_error* _Nullable* _Nullable told) -> material_status {
    return graphics::materials::answered(data::outcomes::borrowed(told), std::expected<void, Failure>{failure(Cause::unsupported, std::format("{} needs a GPU", operation))});
}

}

// --- [SCENES]

#define MATERIAL_EMPTY(name, result, parameters, ...) \
    auto material_##name parameters noexcept -> result { return result(); }

#define MATERIAL_REFUSAL(name, result, parameters, ...) \
    auto material_##name parameters noexcept -> result { return refused(#name, error); }

MATERIAL_SCENE_OPERATIONS(MATERIAL_EMPTY, MATERIAL_REFUSAL)

#undef MATERIAL_REFUSAL
#undef MATERIAL_EMPTY

#pragma clang assume_nonnull end
