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

#include "graphics/scheduling/queue.hpp"
#include "rhino/errors.hpp"
#include "rhino/viewport/passes.hpp"
#include "scenes.hpp"
#include "surfaces.h"
#include "surfaces.hpp"

namespace rhino::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Appearance {
    std::array<std::uint32_t, rhino_shading_most_maps> channels;
    bool clipped;

    auto operator<=>(const Appearance&) const = default;
};

class Engine {
public:
    static auto open(id<MTLDevice> _Nonnull device) -> std::expected<std::shared_ptr<Engine>, values::Rhino_error>;

    auto run(std::span<const graphics::scheduling::Step> steps) const -> std::expected<void, values::Rhino_error>;

    auto device() const -> id<MTLDevice> _Nonnull { return library_.device; }

    auto pipelines() [[clang::lifetimebound]] -> viewport::Pass_pipelines& { return pipelines_; }

    auto stage(const Appearance& appearance) -> std::expected<viewport::Stage, values::Rhino_error>;

private:
    Engine(std::shared_ptr<graphics::scheduling::Queue> queue, id<MTLLibrary> _Nonnull library, id<MTLFunction> _Nonnull vertex);

    std::shared_ptr<graphics::scheduling::Queue> queue_;
    id<MTLLibrary> _Nonnull library_;
    id<MTLFunction> _Nonnull vertex_;
    viewport::Pass_pipelines pipelines_;
    std::map<Appearance, id<MTLFunction>> fragments_{};
    std::mutex gate_{};
};

struct Visibility {
    std::shared_ptr<const View> view;
    id<MTLTexture> _Nonnull numbers;
    id<MTLTexture> _Nonnull depth;
    std::vector<rhino_shading_area> areas;

    static auto of(const Engine& engine, std::shared_ptr<const View> view) -> std::expected<std::shared_ptr<const Visibility>, values::Rhino_error>;

    auto read(const Engine& engine, const rhino_shading_pixels& wanted) const -> std::expected<void, values::Rhino_error>;

    auto grid(std::uint32_t x, std::uint32_t y, std::uint32_t spacing) const -> rhino_shading_grid {
        return {.x = x, .y = y, .spacing = spacing, .instances = view->rows.empty() ? 0U : static_cast<std::uint32_t>(view->scene->instances.size())};
    }
};

struct Finish {
    std::shared_ptr<const Visibility> visibility;
    std::vector<id<MTLTexture>> maps;
    rhino_shading_result result;
    std::array<std::uint32_t, rhino_shading_most_maps> channels;
    std::uint32_t slot;

    static auto of(std::shared_ptr<const Visibility> visibility, const rhino_shading_finish& stated) -> std::expected<Finish, values::Rhino_error>;
};

}

// --- [HANDLES] -------------------------------------------------------------------------

struct rhino_shading_lease {
    std::shared_ptr<rhino::shading::Engine> engine;
    std::shared_ptr<const rhino::shading::View> view;
    std::function<void(std::vector<rhino::shading::Finish>)> show;
    std::mutex gate{};
    std::optional<std::expected<std::shared_ptr<const rhino::shading::Visibility>, rhino::values::Rhino_error>> drawn{};

    auto visibility() -> std::expected<std::shared_ptr<const rhino::shading::Visibility>, rhino::values::Rhino_error>;
};
