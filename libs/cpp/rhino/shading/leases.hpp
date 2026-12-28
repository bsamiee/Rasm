#pragma once

#import <Metal/Metal.h>

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <vector>

#include "engine.hpp"
#include "graphics/materials/texel.h"
#include "pixels.hpp"
#include "rhino/values/errors.hpp"
#include "sights.hpp"
#include "surfaces.h"

namespace rhino::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Pixels {
    std::shared_ptr<const Sight> sight;
    id<MTLTexture> _Nonnull triangles;
    id<MTLTexture> _Nonnull depth;
    id<MTLBuffer> _Nonnull draws;
    std::vector<rhino_shading_draw> records;
    std::vector<rhino_shading_area> areas;

    static auto of(Engine& engine, std::shared_ptr<const Sight> sight) -> std::expected<std::shared_ptr<const Pixels>, values::Rhino_error>;

    auto read(Engine& engine, const rhino_shading_pixels& wanted) const -> std::expected<void, values::Rhino_error>;
};

struct Finish {
    std::shared_ptr<const Pixels> pixels;
    material_texel texel;
    std::vector<id<MTLTexture>> maps;
    Appearance appearance;
    rhino_shading_grid grid;
    std::uint32_t slot;

    static auto of(std::shared_ptr<const Pixels> pixels, const rhino_shading_finish& stated) -> std::expected<Finish, values::Rhino_error>;
};

}

// --- [HANDLES] -------------------------------------------------------------------------

struct rhino_shading_lease {
    std::shared_ptr<rhino::shading::Engine> engine;
    std::shared_ptr<const rhino::shading::Sight> sight;
    std::function<void(std::vector<rhino::shading::Finish>)> show;
    std::mutex gate{};
    std::optional<std::expected<std::shared_ptr<const rhino::shading::Pixels>, rhino::values::Rhino_error>> drawn{};

    auto pixels() -> std::expected<std::shared_ptr<const rhino::shading::Pixels>, rhino::values::Rhino_error>;
};
