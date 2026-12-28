#pragma once

#import <Metal/Metal.h>

#include <array>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <vector>

#include "graphics/materials/texel.h"
#include "graphics/scheduling/queue.hpp"
#include "pixels.hpp"
#include "rhino/errors.hpp"
#include "rhino/viewport/passes.hpp"
#include "sights.hpp"
#include "surfaces.h"

namespace rhino::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Appearance {
    std::array<std::uint32_t, rhino_shading_most_maps> channels;
    bool cut;
    bool translucent;
    bool finished;

    auto operator<=>(const Appearance&) const = default;
};

class Engine {
public:
    static auto open(id<MTLDevice> _Nonnull device) -> std::expected<std::shared_ptr<Engine>, values::Rhino_error>;

    auto run(std::span<const graphics::scheduling::Step> steps) const -> std::expected<void, values::Rhino_error>;

    auto pipelines() -> viewport::Pass_pipelines& { return pipelines_; }

    auto stage(const Appearance& appearance) -> std::expected<viewport::Stage, values::Rhino_error>;

private:
    Engine(std::shared_ptr<graphics::scheduling::Queue> queue, id<MTLLibrary> _Nonnull library);

    std::shared_ptr<graphics::scheduling::Queue> queue_;
    id<MTLLibrary> _Nonnull library_;
    viewport::Pass_pipelines pipelines_;
    id<MTLFunction> _Nullable place_;
    std::map<Appearance, id<MTLFunction>> fragments_{};
    std::mutex gate_{};
};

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
