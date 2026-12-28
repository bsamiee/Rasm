#pragma once

#include <Metal/MTLTexture.h>
#include <objc/objc.h>

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>

#include "bake.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pace.h"
#include "library.hpp"
#include "sampler.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Sampled_surface {
    std::shared_ptr<const Program> program;
    Host_object owner{};
    material_domain domain{};
    Environment environment;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_sampler(const Sampled_surface& surface, std::uint64_t memory, scheduling_pace pace)
    -> std::expected<std::unique_ptr<material_sampler, std::constant_wrapper<material_sampler_destroy>>, scheduling::Failure>;

auto edit_sampler(material_sampler& sampler, const Sampled_surface& surface, bool surrounded) -> std::expected<void, scheduling::Failure>;

auto form_rows(material_sampler& sampler, const material_points& points, id<MTLTexture> rows, std::uint64_t row_mask, Progress progress) -> std::expected<void, scheduling::Failure>;

}

#pragma clang assume_nonnull end
