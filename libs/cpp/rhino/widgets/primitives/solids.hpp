#include <cstdint>
#include <memory>
#include <optional>
#include <vector>

#include "rhino/identities.h"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/styles.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct List;
struct Primitive_cache;
class Reader;
struct Scene;
struct View;

struct Render_form {
    std::shared_ptr<const ON_Brep> form;
    ON_SHA1_Hash parameters;
};

struct Solid {
    std::unique_ptr<ON_Annotation, std::default_delete<ON_Object>> annotation{};
    std::shared_ptr<const ON_Brep> form{};
    std::vector<ON_NurbsCurve> edges{};
    std::unique_ptr<CRhinoObject> silhouette{};
    CRhinoSubDDisplay subd{};
    CRhinoCacheHandle wires{};
    std::optional<CDisplayPipelineMaterial> material{};
    std::optional<Render_form> rendered{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PRIMITIVES]

auto render_form(Solid& solid [[clang::lifetimebound]], CRhinoCacheHandle& filled, std::optional<const CRhinoDoc&> document) -> std::optional<const ON_Brep&>;

auto object_of(std::optional<const CRhinoDoc&> document, const rhino_uuid& id) -> std::optional<const CRhinoObject&>;

// --- [BUILDS]

auto build_geometry(const Reader& reader, const rhino_geometry_primitive& geometry) -> Primitive_cache;

// --- [DRAWING]

auto draw_geometry(Scene& state,
    const Reader& reader,
    const rhino_geometry_primitive& row,
    std::uint32_t primitive,
    const Resolved_style& style,
    viewport::Depth_test::Shown shown,
    const View& view,
    CRhinoDisplayPipeline& pipeline,
    std::optional<const List&> live) -> void;

}
