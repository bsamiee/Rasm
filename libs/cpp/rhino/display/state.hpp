#pragma once

#include <array>
#include <cstddef>
#include <expected>
#include <memory>
#include <optional>
#include <span>
#include <variant>
#include <vector>

#include "rhino/display/display.h"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/status.hpp"

// --- [MODELS] --------------------------------------------------------------------------

struct RasmRhinoPriorFrame {
    CDisplayPipelineAttributes attributes;
    std::optional<std::vector<ON_Light>> lights;
    bool projection;
    bool depth;
};

namespace rasm::rhino::display {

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

class Host {
public:
    explicit Host(RasmRhinoHandle list) noexcept
        : list_{list} {}
    Host(const Host&) = delete("host owns the SDK object drawing its list");
    Host(Host&&) = delete("host owns the SDK object drawing its list");
    auto operator=(const Host&) -> Host& = delete("host owns the SDK object drawing its list");
    auto operator=(Host&&) -> Host& = delete("host owns the SDK object drawing its list");
    virtual ~Host() = default;

    auto list() const noexcept -> RasmRhinoHandle { return list_; }

    virtual auto shows(const CRhinoViewport& viewport) const -> bool = 0;

    virtual auto extends(const CRhinoViewport& viewport) const -> bool = 0;

private:
    RasmRhinoHandle list_;
};

struct List;

struct State {
    Pool<Image> images;
    Pool<std::shared_ptr<List>> lists;
    Pool<std::unique_ptr<Host>> hosts;
    std::unique_ptr<CRhinoDisplayConduit> extents{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto frame_of(CRhinoDisplayPipeline& pipeline, double tolerance) -> RasmRhinoFrame;

auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<ON_Light>, Refusal>;

auto push(CRhinoDisplayPipeline& pipeline, std::optional<const ON_Viewport&> projection, std::optional<std::span<const ON_Light>> lights, bool clears_depth)
    -> std::expected<std::unique_ptr<RasmRhinoPriorFrame>, Refusal>;

auto pop(CRhinoDisplayPipeline& pipeline, std::unique_ptr<RasmRhinoPriorFrame> prior) -> std::expected<void, Refusal>;

auto restore(CRhinoDisplayPipeline& pipeline, std::unique_ptr<RasmRhinoPriorFrame> prior) -> void;

auto draw(Svg& svg, CRhinoDisplayPipeline& pipeline, const RasmRhinoViewportRectangle& destination) -> std::expected<void, Refusal>;

auto draw(Image& image, CRhinoDisplayPipeline& pipeline, const RasmRhinoViewportRectangle& destination) -> std::expected<void, Refusal>;

auto release(State& state, RasmRhinoHandle handle) -> std::expected<void, Refusal>;

}
