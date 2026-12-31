#pragma once

// IWYU pragma: begin_exports
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>

#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/pace.h"

#include "bake.hxx"
#include "library.hxx"
#include "sampler.h"
// IWYU pragma: end_exports

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Sampled_surface {
    static constexpr auto usual_memory = std::uint64_t{1U} << 28U;

    std::shared_ptr<const Program> program;
    Host_object owner{};
    material_domain domain{};
    Environment environment;
    bool spatial{domain.placement.texel <= 0.0F};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_sampler(const Sampled_surface& surface, std::uint64_t memory, scheduling_pace pace)
    -> std::expected<std::unique_ptr<material_sampler, std::constant_wrapper<material_sampler_destroy>>, scheduling::Failure>;

auto edit_sampler(material_sampler& sampler, const Sampled_surface& surface, bool surrounded) -> std::expected<void, scheduling::Failure>;

auto form_rows(material_sampler& sampler, const material_points& points, id<MTLTexture> _Nullable depths, id<MTLTexture> rows, std::uint64_t row_mask, Progress progress)
    -> std::expected<void, scheduling::Failure>;

}

#pragma clang assume_nonnull end
