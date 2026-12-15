#include "rhino/viewport/tiles.h"

#include <array>
#include <cstdint>
#include <expected>
#include <optional>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_tile(const CRhinoPrintInfo& info, std::optional<const CDisplayPipelineAttributes&> attributes, const rasm_rhino_region& tile, const rasm_rhino_rows& receiver)
    -> std::expected<void, values::Rhino_error> {
    CRhinoDib dib;
    CDisplayPipelineAttributes used = attributes ? *attributes : info.DisplayAttributes();
    const std::int64_t right = std::int64_t{tile.x} + tile.width;
    const std::int64_t bottom = std::int64_t{tile.y} + tile.height;
    return values::require(tile.width > 0 && tile.height > 0 && std::in_range<int>(right) && std::in_range<int>(bottom), values::Rhino_error::invalid)
        .and_then([&info] { return values::present(info.GetRhinoViewport(), values::Rhino_error::missing); })
        .and_then([&](const CRhinoViewport& viewport) {
            return values::present(viewport.DisplayPipeline(), values::Rhino_error::missing).and_then([&](CRhinoDisplayPipeline& pipeline) {
                return values::require(
                    info.DrawTileToDib(dib, ON_4iRect{tile.x, tile.y, static_cast<int>(right), static_cast<int>(bottom)}, viewport, &pipeline, &used), values::Rhino_error::declined);
            });
        })
        .and_then([&dib] { return values::pixels_of(dib); })
        .transform([&receiver](const rasm_rhino_pixels& block) { values::deliver(receiver, std::array{block}); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_print_tile_draw(const void* print_info, const void* _Nullable attributes, rasm_rhino_region tile, rasm_rhino_rows pixels) noexcept {
    return values::boundary(
        [attributes, &tile, &pixels](const CRhinoPrintInfo& info) { return draw_tile(info, values::borrowed(static_cast<const CDisplayPipelineAttributes*>(attributes)), tile, pixels); },
        values::borrowed(static_cast<const CRhinoPrintInfo*>(print_info)));
}

}
