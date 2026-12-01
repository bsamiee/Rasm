#pragma once

#include <array>
#include <cstddef>
#include <expected>
#include <memory>
#include <variant>
#include <vector>

#include "rhino/display/display.h"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

// --- [MODELS] --------------------------------------------------------------------------

struct Bitmap {
    std::vector<std::byte> pixels;
    int width;
    int height;
    int row_stride;
    CRhinoCacheHandle cache;
    std::array<std::array<CRhinoCacheHandle, 3>, 3> slices;
};

struct Raster {
    unsigned int viewport;
    unsigned int frame;
    std::unique_ptr<CRhinoDib> dib;
};

struct Svg {
    ON_wString text;
    std::vector<Raster> rasters;
};

using Image = std::variant<Bitmap, Svg>;

// --- [SERVICES] ------------------------------------------------------------------------

class Host;

struct List;

struct State {
    Pool<Image> images;
    Pool<std::shared_ptr<List>> lists;
    Pool<std::unique_ptr<Host>> hosts;
    std::unique_ptr<CRhinoDisplayConduit> extents;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw(Svg& svg, CRhinoDisplayPipeline& pipeline, const RasmRhinoViewportRectangle& destination) -> std::expected<void, Refusal>;

auto draw(Image& image, CRhinoDisplayPipeline& pipeline, const RasmRhinoViewportRectangle& destination) -> std::expected<void, Refusal>;

auto release(State& state, RasmRhinoHandle handle) -> std::expected<void, Refusal>;

}
