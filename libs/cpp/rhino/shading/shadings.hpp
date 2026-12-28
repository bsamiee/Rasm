#pragma once

#import <Metal/Metal.h>

#include <cstdint>
#include <expected>
#include <map>
#include <memory>
#include <optional>
#include <span>
#include <stop_token>
#include <utility>
#include <vector>

#include "data/handles/slot_map.hpp"
#include "engine.hpp"
#include "leases.hpp"
#include "pieces.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/identities.hpp"
#include "rhino/values/registrations.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/passes.hpp"
#include "sights.hpp"
#include "surfaces.h"

namespace rhino::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Surroundings {
    id<MTLTexture> _Nonnull radiance;
    id<MTLTexture> _Nonnull filtered;
    rhino_shading_environment stated;

    static auto of(const rhino_shading_environment& stated) -> std::expected<Surroundings, values::Rhino_error>;
};

class Shading final : public CRhinoDisplayConduit, public viewport::Display_registration, public std::enable_shared_from_this<Shading> {
public:
    Shading(std::uint32_t document, rhino_shading_flags flags, values::Registration<rhino_shading_callbacks> registration);

    ~Shading() override;

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool& terminate) -> bool override;

    auto set(std::vector<Surface> surfaces) -> void;

    auto set(std::optional<Surroundings> surroundings) -> void;

    auto lease(const ON_UUID& viewport) -> std::expected<std::unique_ptr<rhino_shading_lease>, values::Rhino_error>;

    values::Registration<rhino_shading_callbacks> callbacks;

private:
    struct View {
        std::shared_ptr<const Sight> published{};
        std::shared_ptr<const Sight> now{};
        id<MTLBuffer> _Nullable draws{};
        id<MTLBuffer> _Nullable cuts{};
        std::uint32_t frame{};
        std::map<std::uint32_t, Finish> shown{};
    };

    auto view_of(const ON_UUID& viewport) const -> std::optional<const View&>;

    auto shade(CRhinoDisplayPipeline& pipeline, bool translucent) -> std::expected<void, values::Rhino_error>;

    auto look(CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, View& view, rhino_shading_event_kind kind) -> std::expected<void, values::Rhino_error>;

    auto composite(const CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, const View& view, bool translucent) const -> std::expected<void, values::Rhino_error>;

    auto show(std::vector<Finish> finishes) -> void;

    auto forget_closed(const ON_UUID& drawn) -> void;

    auto redraw() const -> void;

    auto redraw(const ON_UUID& viewport) const -> void;

    std::uint32_t document_;
    rhino_shading_flags flags_;
    std::shared_ptr<Engine> engine_{};
    std::shared_ptr<const std::vector<Surface>> surfaces_{std::make_shared<const std::vector<Surface>>()};
    std::optional<Surroundings> surroundings_{};
    Pieces pieces_{};
    std::map<ON_UUID, View, decltype(values::uuid_less)> views_{};
    std::optional<View> awaited_{};
    std::uint64_t generations_{};
};

struct Shadings {
    static constexpr std::uint32_t pool_count{1U};

    const std::stop_token closing;
    data::handles::Slot_map<std::shared_ptr<Shading>, rhino_handle, values::Rhino_error> shadings;

    explicit Shadings(std::uint32_t first_pool, std::stop_token session = {})
        : closing{std::move(session)}, shadings{first_pool} {}

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> { return shadings.take(handle).transform(viewport::Display_registration::retire); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto add_shading(Shadings& shadings, std::uint32_t document, rhino_shading_flags flags, rhino_shading_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

auto set_surfaces(const Shadings& shadings, rhino_handle shading, const rhino_shaded_surface* _Nullable surfaces, std::size_t count) -> std::expected<void, values::Rhino_error>;

auto set_environment(const Shadings& shadings, rhino_handle shading, const rhino_shading_environment* _Nullable environment) -> std::expected<void, values::Rhino_error>;

auto open_lease(const Shadings& shadings, rhino_handle shading, const rhino_uuid& viewport, rhino_shading_view& view) -> std::expected<std::unique_ptr<rhino_shading_lease>, values::Rhino_error>;

}
