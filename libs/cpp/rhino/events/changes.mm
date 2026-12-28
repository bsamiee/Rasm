#include "changes.hxx"

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>

#include "rhino/errors.hxx"
#include "rhino/registrations.hxx"
#include "rhino/render/sessions.hxx"

namespace rhino::events {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto advance(std::atomic<std::uint64_t>& count) -> void { count.fetch_add(1U, std::memory_order_relaxed); }

// --- [TYPES] ---------------------------------------------------------------------------

class Document_watcher final : public CRhinoEventWatcher {
public:
    explicit Document_watcher(Document_changes& changes)
        : CRhinoEventWatcher{true, true}, changes_{changes} {
        Register();
        Enable(TRUE);
    }

    ~Document_watcher() override { UnRegister(); }

    // --- [SHAPES]

    auto OnAddObject(CRhinoDoc&, CRhinoObject&) -> void override { advance(changes_.get().shapes); }

    auto OnDeleteObject(CRhinoDoc&, CRhinoObject&) -> void override { advance(changes_.get().shapes); }

    auto OnUnDeleteObject(CRhinoDoc&, CRhinoObject&) -> void override { advance(changes_.get().shapes); }

    auto OnModifyObjectAttributes(CRhinoDoc&, CRhinoObject&, const CRhinoObjectAttributes&) -> void override { advance(changes_.get().shapes); }

    auto OnUpdateObjectMesh(CRhinoDoc&, CRhinoObject&, ON::mesh_type) -> void override { advance(changes_.get().shapes); }

    auto OnDocumentPropertiesChanged(CRhinoDoc&) -> void override { advance(changes_.get().shapes); }

    auto LayerTableEvent(layer_event, const CRhinoLayerTable&, int, const ON_Layer*) -> void override { advance(changes_.get().shapes); }

    auto InstanceDefinitionTableEvent(idef_event, const CRhinoInstanceDefinitionTable&, int, const ON_InstanceDefinition*) -> void override { advance(changes_.get().shapes); }

    // --- [LOOKS]

    auto OnAppSettingsChanged(const CRhinoAppSettings&) -> void override { advance(changes_.get().looks); }

    auto LinetypeTableEvent(linetype_event, const CRhinoLinetypeTable&, int, const ON_Linetype*) -> void override { advance(changes_.get().looks); }

    auto LightTableEvent(light_event, const CRhinoLightTable&, int, const ON_Light*) -> void override { advance(changes_.get().looks); }

    auto MaterialTableEvent(material_event, const CRhinoMaterialTable&, int, const ON_Material*) -> void override { advance(changes_.get().looks); }

    auto TextureMappingTableEvent(texture_mapping_event, const CRhinoTextureMappingTable&, int, const ON_TextureMapping*) -> void override { advance(changes_.get().looks); }

    auto DimStyleTableEvent(dimstyle_event, const CRhinoDimStyleTable&, int, const ON_DimStyle*) -> void override { advance(changes_.get().looks); }

    auto HatchPatternTableEvent(hatchpattern_event, const CRhinoHatchPatternTable&, int, const ON_HatchPattern*) -> void override { advance(changes_.get().looks); }

private:
    std::reference_wrapper<Document_changes> changes_;
};

class Render_watcher final : public CRhRdkEventWatcher {
public:
    explicit Render_watcher(Document_changes& changes)
        : changes_{changes} {
        Enable(true);
    }

    auto OnRenderingSettingsChanged(const CRhRdkDocument&, rendering_info, const void*) -> void override { advance(changes_.get().looks); }

    auto OnUndoRedo(const CRhRdkDocument&, bool) -> void override { advance(changes_.get().looks); }

    auto OnCustomRenderMeshesChanged(const CRhRdkDocument&, const CRhinoObject*, eCRMChanged) -> void override { advance(changes_.get().shapes); }

    auto OnContentChanged(const CRhRdkContent&, const CRhRdkContent&, RhRdkChangeContext) -> void override { advance(changes_.get().looks); }

private:
    std::reference_wrapper<Document_changes> changes_;
};

struct Watched_documents final : Document_changes {
    Document_watcher tables{*this};
    std::unique_ptr<Render_watcher> rendering{render::require_rdk(values::Rhino_error::missing) ? std::make_unique<Render_watcher>(*this) : nullptr};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto watch_documents() -> std::shared_ptr<const Document_changes> {
    [[clang::no_destroy]] static constinit std::weak_ptr<Watched_documents> current{};
    return values::shared_while_held(current, [] static { return std::make_shared<Watched_documents>(); });
}

}
