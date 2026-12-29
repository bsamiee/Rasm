#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <optional>
#include <string_view>

#include "data/outcomes/borrowed.hxx"
#include "graphics/materials/library.h"
#include "graphics/materials/records.hxx"
#include "graphics/materials/scene.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/light/sources.h"

#pragma clang assume_nonnull begin

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto refused(std::string_view operation, std::optional<void* _Nullable&> told) -> scheduling_status {
    return graphics::materials::answered(told, graphics::scheduling::contain([&] -> std::expected<void, graphics::scheduling::Failure> {
        return graphics::scheduling::failure(graphics::scheduling::Cause::unsupported, std::format("{} needs a GPU", operation));
    }));
}

}

// --- [SCENES]

auto material_scene_supported(const material_library*) noexcept -> bool { return false; }

auto material_lighting_create(material_library*, const material_light_sources* _Nullable, material_lighting* _Nullable* _Nonnull, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return refused(__func__, data::outcomes::borrowed(error));
}

auto material_lighting_edit(material_lighting*, const material_light_sources* _Nullable, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return refused(__func__, data::outcomes::borrowed(error));
}

auto material_lighting_sources_read(const material_lighting*) noexcept -> material_light_sources { return {}; }

auto material_lighting_environment_read(const material_lighting*, METAL_OBJECT(MTLTexture) _Nullable* _Nullable, METAL_OBJECT(MTLTexture) _Nullable* _Nullable, shading_light* _Nullable) noexcept
    -> shading_light_environment {
    return {};
}

auto material_lighting_destroy(material_lighting* _Nullable) noexcept -> void {}

auto material_scene_create(material_library*, const material_shape*, std::size_t, const std::uint32_t* _Nullable, material_scene* _Nullable* _Nonnull, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return refused(__func__, data::outcomes::borrowed(error));
}

auto material_scene_edit(material_scene*, const material_shape*, std::size_t, const std::uint32_t* _Nullable, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return refused(__func__, data::outcomes::borrowed(error));
}

auto material_scene_bounds_read(const material_scene*) noexcept -> material_bounds { return {}; }

auto material_scene_shot_read(const material_scene*, material_view, float) noexcept -> material_shot { return {}; }

auto material_scene_render(material_scene*,
    const material_lighting* _Nullable,
    const material_shot*,
    std::size_t,
    const material_picture*,
    scheduling_pace,
    const std::uint32_t* _Nullable,
    void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return refused(__func__, data::outcomes::borrowed(error));
}

auto material_scene_samples_read(const material_scene*, METAL_OBJECT(MTLTexture)) noexcept -> std::uint32_t { return {}; }

auto material_scene_destroy(material_scene* _Nullable) noexcept -> void {}

#pragma clang assume_nonnull end
