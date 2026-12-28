#pragma once

#include <cstdint>
#include <expected>
#include <memory>
#include <mutex>
#include <optional>
#include <stop_token>
#include <utility>

#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/slot_map.hpp"
#include "surfaces.h"

namespace rhino::shading {

// --- [TYPES] ---------------------------------------------------------------------------

class Engine;
struct Shading;
struct View;
struct Visibility;

class Shadings {
public:
    static constexpr std::uint32_t pool_count{1U};

    Shadings(std::uint32_t first_pool, std::stop_token session)
        : closing_{std::move(session)}, shadings_{first_pool} {}

    auto add(std::uint32_t document, rhino_shading_flags flags, rhino_shading_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

    auto apply(const rhino_shading_edit& edit, rhino_handle shading) const -> std::expected<void, values::Rhino_error>;

    auto open(rhino_shading_view& view, rhino_handle shading, const rhino_uuid& viewport) const -> std::expected<std::unique_ptr<rhino_shading_snapshot>, values::Rhino_error>;

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error>;

private:
    const std::stop_token closing_;
    values::Slot_map<std::shared_ptr<Shading>> shadings_;
};

}

// --- [HANDLES] -------------------------------------------------------------------------

struct rhino_shading_snapshot {
    std::shared_ptr<rhino::shading::Engine> engine;
    std::shared_ptr<const rhino::shading::View> view;
    std::weak_ptr<rhino::shading::Shading> shading;
    std::mutex gate{};
    std::optional<std::expected<std::shared_ptr<const rhino::shading::Visibility>, rhino::values::Rhino_error>> drawn{};

    auto visibility() -> std::expected<std::shared_ptr<const rhino::shading::Visibility>, rhino::values::Rhino_error>;
};
