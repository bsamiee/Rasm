#pragma once

#import <Metal/Metal.h>
#include <ankerl/unordered_dense.h>

#include <atomic>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <map>
#include <memory>
#include <optional>
#include <span>
#include <stop_token>
#include <type_traits>
#include <utility>
#include <vector>

#include "leases.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/registrations.hpp"
#include "rhino/slot_map.hpp"
#include "rhino/viewport/passes.hpp"
#include "scenes.hpp"
#include "surfaces.h"

namespace rhino::shading {

// --- [TYPES] ---------------------------------------------------------------------------

class Document_changes final : public CRhinoEventWatcher {
public:
    Document_changes() {
        Register();
        Enable(TRUE);
    }

    ~Document_changes() override { UnRegister(); }

    auto count() const -> std::uint64_t { return count_.load(std::memory_order_relaxed); }

    auto OnAddObject(CRhinoDoc&, CRhinoObject&) -> void override { add(); }

    auto OnDeleteObject(CRhinoDoc&, CRhinoObject&) -> void override { add(); }

    auto OnUnDeleteObject(CRhinoDoc&, CRhinoObject&) -> void override { add(); }

    auto OnModifyObjectAttributes(CRhinoDoc&, CRhinoObject&, const CRhinoObjectAttributes&) -> void override { add(); }

    auto OnUpdateObjectMesh(CRhinoDoc&, CRhinoObject&, ON::mesh_type) -> void override { add(); }

    auto OnDocumentPropertiesChanged(CRhinoDoc&) -> void override { add(); }

    auto LayerTableEvent(layer_event, const CRhinoLayerTable&, int, const ON_Layer*) -> void override { add(); }

    auto InstanceDefinitionTableEvent(idef_event, const CRhinoInstanceDefinitionTable&, int, const ON_InstanceDefinition*) -> void override { add(); }

private:
    auto add() -> void { count_.fetch_add(1U, std::memory_order_relaxed); }

    std::atomic<std::uint64_t> count_{};
};

struct Surroundings {
    id<MTLTexture> _Nonnull radiance;
    id<MTLTexture> _Nonnull filtered;
    rhino_shading_environment stated;
};

struct Viewport {
    std::shared_ptr<const View> published{};
    std::shared_ptr<const View> now{};
    std::map<std::uint32_t, Finish> shown{};
    std::vector<Run> runs{};
    id<MTLBuffer> _Nullable rows{};
    std::uint32_t frame{};

    auto number_of(std::uint32_t instance) const -> std::uint32_t;
};

struct Shading final : CRhinoDisplayConduit, values::Live_registration, std::enable_shared_from_this<Shading> {
    values::Registration<rhino_shading_callbacks> callbacks;
    std::uint32_t document;
    rhino_shading_flags flags;
    std::shared_ptr<Engine> engine{};
    std::shared_ptr<const std::vector<Surface>> surfaces{std::make_shared<const std::vector<Surface>>()};
    std::flat_set<std::uint32_t> slots{};
    std::optional<Surroundings> surroundings{};
    Document_changes changes{};
    Mesh_cache meshes{};
    std::shared_ptr<const Scene> scene{};
    std::map<ON_UUID, Viewport, std::remove_cv_t<decltype(values::uuid_less)>> viewports{};
    std::optional<Viewport> awaited{};
    std::uint64_t generation{};

    Shading(std::uint32_t shaded, rhino_shading_flags outputs, values::Registration<rhino_shading_callbacks> registration);
    ~Shading() override;

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool& terminate) -> bool override;

    auto set(std::span<const rhino_shaded_surface> stated) -> std::expected<void, values::Rhino_error>;

    auto set(std::optional<const rhino_shading_environment&> stated) -> std::expected<void, values::Rhino_error>;

    auto lease(const ON_UUID& viewport, rhino_shading_view& view) -> std::expected<std::unique_ptr<rhino_shading_lease>, values::Rhino_error>;

private:
    auto hide(const CRhinoDisplayPipeline& pipeline) const -> std::expected<void, values::Rhino_error>;

    auto shade(CRhinoDisplayPipeline& pipeline, bool translucent) -> std::expected<void, values::Rhino_error>;

    auto look(CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, Viewport& into, rhino_shading_event_kind kind) -> std::expected<void, values::Rhino_error>;

    auto composite(const CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, const Viewport& drawn, bool translucent) const -> std::expected<void, values::Rhino_error>;

    auto show(const View& view, std::vector<Finish> finishes) -> void;

    auto redraw(const std::optional<ON_UUID>& viewport = std::nullopt) const -> void;
};

struct Shadings {
    static constexpr std::uint32_t pool_count{1U};

    const std::stop_token closing;
    values::Slot_map<std::shared_ptr<Shading>> shadings;

    explicit Shadings(std::uint32_t first_pool, std::stop_token session = {})
        : closing{std::move(session)}, shadings{first_pool} {}

    auto add(std::uint32_t document, rhino_shading_flags flags, rhino_shading_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> { return shadings.take(handle).transform(values::Live_registration::retire); }
};

}
