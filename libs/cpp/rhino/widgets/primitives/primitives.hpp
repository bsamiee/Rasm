#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "fills.hpp"
#include "rhino/errors.hpp"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/styles/styles.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "rulers.hpp"
#include "solids.hpp"
#include "strokes.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Capture;
struct List;
class Reader;
struct Scene;
struct View;

struct Primitive_cache {
    std::optional<Primitive_key> key{};
    std::vector<Stroke> strokes{};
    std::optional<Text> text{};
    std::unique_ptr<ON_Hatch, std::default_delete<ON_Object>> fill{};
    std::optional<Gradient> gradient{};
    std::unique_ptr<ON_HatchPattern> hatch{};
    std::unique_ptr<Solid> solid{};
    CRhinoCacheHandle filled{};
    Marks marks{};
    std::shared_ptr<Capture> capture{};
    ON_BoundingBox bounds{};
    ON_3dPoint anchor{ON_3dPoint::UnsetPoint};
    std::optional<ON_2dVector> image_half{};

    auto image_box(const ON_Xform& screen, double dpi) const -> ON_BoundingBox;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw(Scene& state,
    const Reader& reader,
    std::uint32_t primitive,
    std::uint32_t copy,
    const Resolved_style& style,
    viewport::Depth_test::Shown shown,
    const View& view,
    CRhinoDisplayPipeline& pipeline,
    std::optional<const List&> live) -> std::expected<void, values::Rhino_error>;

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Resolved_style& style) -> void;

auto draw_cache(Scene& state, const Reader& reader, std::uint32_t primitive, const Resolved_style& style, viewport::Depth_test::Shown shown, const View& view, CRhinoDisplayPipeline& pipeline) -> void;

}
