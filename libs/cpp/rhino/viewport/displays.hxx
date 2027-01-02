#pragma once

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <stop_token>
#include <utility>
#include <variant>
#include <vector>

#include <boost/scope/scope_exit.hpp>
#include <rhinoSdkChannelAttributes.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/pixels.hxx"
#include "rhino/slot_map.hxx"
#include "rhino/views.h"

#include "captures.h"
#include "drawings.h"
#include "frames.h"
#include "modes.h"
#include "picks.h"
#include "views.h"

extern "C" auto CRhinoDisplayPen_Delete(CRhinoDisplayPen* _Nonnull pen) noexcept -> void;
extern "C" auto CRhino2dDisplayPath_Delete(CRhino2dDisplayPath* _Nonnull path) noexcept -> void;

namespace rhino::viewport {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FRAMES]

struct Frame_pass {
    unsigned serial;
    unsigned started;
    int pass;
    int level;
    int eye;
    std::optional<unsigned> stage;
    CRhinoDisplayEngine* _Nullable engine;

    explicit Frame_pass(CRhinoDisplayPipeline& pipeline)
        : serial{pipeline.RuntimeSerialNumber()},
          started{pipeline.m_nFrameStartTime},
          pass{pipeline.RenderPass()},
          level{pipeline.NestLevel()},
          eye{pipeline.ActiveStereoProjection()},
          stage{data::outcomes::borrowed(pipeline.ChannelAttrs()).transform(&CChannelAttributes::m_nActiveChannel)},
          engine{pipeline.Engine()} {}

    auto operator==(const Frame_pass&) const noexcept -> bool = default;
};

struct Clipping {
    ON_SimpleArray<ON_ClippingPlaneInfo> planes{};
    bool enabled{true};

    static auto of(const CRhinoDisplayPipeline& pipeline) -> Clipping;

    static auto depth_of(const ON_ClippingPlaneInfo& plane) -> double { return plane.DepthEnabled() ? plane.Depth() : std::numeric_limits<double>::infinity(); }

    auto with(const ON_UUID& id, const ON_PlaneEquation& removed) const -> Clipping;

    auto reaching(const CRhinoDisplayPipeline& pipeline, const ON_BoundingBox& box) const -> Clipping;

    auto holds(const Clipping& other) const -> bool {
        return std::ranges::all_of(other.planes, [this](const ON_ClippingPlaneInfo& plane) { return std::ranges::contains(planes, plane.m_plane_id, &ON_ClippingPlaneInfo::m_plane_id); });
    }

    auto same_planes(const Clipping& other) const -> bool {
        return enabled == other.enabled && std::ranges::equal(planes, other.planes, [](const ON_ClippingPlaneInfo& left, const ON_ClippingPlaneInfo& right) static {
            return left.m_plane_id == right.m_plane_id && left.m_bEnabled == right.m_bEnabled && left.m_plane_equation == right.m_plane_equation
                   && ON_CompareDouble(depth_of(left), depth_of(right)) == 0;
        });
    }

    auto apply(CRhinoDisplayPipeline& pipeline) const -> void;
};

struct Object_clipping {
    Clipping clipping;
    std::vector<std::reference_wrapper<const CRhinoClippingPlaneObject>> sparing;

    static auto of(const Clipping& clipping, const CRhinoObject& object) -> Object_clipping;

    auto within(const CRhinoObject& member) const -> Object_clipping;

    auto divisions(const CRhinoObject& object) const -> std::vector<Clipping>;
};

struct Side {
    ON_UUID viewport;
    ON_2dPoint through;
    ON_2dVector toward;

    static auto of(const rhino_view_side& side) -> std::expected<Side, values::Rhino_error>;

    auto splits(const CRhinoDisplayPipeline& pipeline) const -> bool;

    auto kept(const CRhinoDisplayPipeline& pipeline) const -> std::optional<ON_PlaneEquation>;
};

struct Offscreen_shot {
    std::reference_wrapper<const ON_Viewport> camera;
    std::reference_wrapper<const CDisplayPipelineAttributes> attributes;
    std::optional<CRhinoDisplayPipeline&> parent{};
    std::optional<const ObjectArray&> subjects{};
    std::span<const ON_PlaneEquation> sections{};
    std::optional<const ON_3dmView&> focus{};
    std::optional<const rhino_frame_mask&> mask{};
    CDisplayPipelineAttributes::ContextsForDrawToDC context{CDisplayPipelineAttributes::ContextsForDrawToDC::kViewCapture};
    float scale{1.0F};
    bool conduits{};
    std::function<std::expected<void, values::Rhino_error>(CRhinoDisplayPipeline&)> before_frame{};
    std::function<std::expected<void, values::Rhino_error>(CRhinoDisplayPipeline&)> in_frame{};
    std::optional<CRhinoDib&> destination{};
};

class Offscreen {
public:
    auto draw(CRhinoDoc& document, const CRhinoViewport& source, const Offscreen_shot& shot) [[clang::lifetimebound]] -> std::expected<std::reference_wrapper<CRhinoDib>, values::Rhino_error>;

    auto renderer() const -> std::shared_ptr<RhRdk::Realtime::DisplayMode> { return pipeline_ ? pipeline_->RealtimeDisplayMode() : nullptr; }

    auto follows(const CRhinoViewport& source) const -> bool {
        return data::outcomes::borrowed(source.DisplayPipeline())
            .transform([this](const CRhinoDisplayPipeline& shown) { return pipeline_ && pipeline_->ClonedFrom() == shown.RuntimeSerialNumber(); })
            .value_or(false);
    }

    auto close() noexcept -> void {
        detach();
        pipeline_.reset();
    }

private:
    auto detach() noexcept -> void;

    CRhinoViewport target_{};
    CRhinoDib bitmap_{};
    std::unique_ptr<CRhinoDisplayPipeline> pipeline_{};
};

// --- [DRAWINGS]

struct Bitmap {
    std::vector<std::byte> pixels;
    CRhinoCacheHandle cache{};
    std::array<CRhinoCacheHandle, 9> slices{};
    values::Pixel_layout layout;
    rhino_region region;
    int row_stride;
    bool bottom_up;
};

struct Path {
    struct Stroke {
        std::unique_ptr<CRhinoDisplayPen, std::constant_wrapper<CRhinoDisplayPen_Delete>> pen;
        CRhinoCacheHandle cache{};
    };

    struct Gradient {
        std::vector<std::int32_t> colors;
        std::vector<double> stops;
        ON_3dPoint from;
        ON_3dPoint to;
        float repeat;
        bool linear;
    };

    struct Texture {
        std::unique_ptr<CRhinoDib> image;
        ON_Xform placement;
        float opacity;
    };

    struct Fill : std::variant<std::monostate, rhino_color, Gradient, Texture> {
        using variant::variant;
    };

    std::unique_ptr<CRhino2dDisplayPath, std::constant_wrapper<CRhino2dDisplayPath_Delete>> outline;
    std::optional<Stroke> stroke;
    Fill fill;
    CRhinoCacheHandle fill_cache{};
};

struct Drawing : std::variant<Bitmap, Path> {
    using variant::variant;
};

// --- [PICKS]

struct Registered_pick_filter;

struct Pick_filters {
    Pick_filters(std::uint32_t serial, std::stop_token closing);

    auto add(const rhino_pick_filter& described, rhino_pick_filter_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error>;

private:
    const std::stop_token closing_;
    values::Slot_map<std::shared_ptr<Registered_pick_filter>> filters_;
};

// --- [STATE]

class View_render;

struct Settings;
struct Pipeline;

struct Displays {
    static constexpr std::uint32_t pool_count{4U};

    const std::stop_token closing;
    values::Slot_map<std::shared_ptr<Drawing>> drawings;
    values::Slot_map<std::shared_ptr<Pipeline>> pipelines;
    values::Slot_map<std::shared_ptr<Settings>> settings;
    values::Slot_map<std::shared_ptr<View_render>> renders;

    explicit Displays(std::uint32_t first_pool, std::stop_token session = {})
        : closing{std::move(session)}, drawings{first_pool}, pipelines{first_pool + 1U}, settings{first_pool + 2U}, renders{first_pool + 3U} {}

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOKUPS]

inline auto viewport_of(unsigned int serial) -> std::optional<CRhinoViewport&> { return data::outcomes::borrowed(CRhinoViewport::FromRuntimeSerialNumber(serial)); }

inline auto viewport_of(unsigned int serial, unsigned int document) -> std::optional<CRhinoViewport&> {
    return viewport_of(serial).and_then([document](CRhinoViewport& found) { return data::outcomes::borrowed(found.DocumentRuntimeSerialNumber() == document ? &found : nullptr); });
}

inline auto pipeline_of(const CRhinoViewport& viewport) -> std::expected<std::reference_wrapper<CRhinoDisplayPipeline>, values::Rhino_error> {
    return data::outcomes::present(viewport.DisplayPipeline(), values::Rhino_error::missing);
}

inline auto hosts_renderer(const CDisplayPipelineAttributes& style) -> bool { return !ON_UuidIsNil(style.RealtimeDisplayId()) || style.Id() == CRhinoDisplayAttrsMgr::RaytracedModeId(); }

auto detail_in(const CRhinoDoc& document [[clang::lifetimebound]], const ON_UUID& id) -> std::optional<const CRhinoDetailViewObject&>;

auto viewport_in(const CRhinoDoc& document [[clang::lifetimebound]], const rhino_uuid& id) -> std::expected<std::reference_wrapper<CRhinoViewport>, values::Rhino_error>;

auto viewport_in(std::uint32_t document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<CRhinoViewport>, values::Rhino_error>;

auto set_camera(CRhinoViewport& viewport, ON_Viewport camera, const ON_UUID& id, const ON_3dPoint& target, bool record) -> std::expected<void, values::Rhino_error>;

// --- [FRAMES]

inline auto active_viewport_of(const CRhinoDisplayPipeline& pipeline) -> std::optional<const CRhinoViewport&> {
    const auto* const detail = pipeline.InDetailViewDraw();
    return data::outcomes::borrowed(detail != nullptr ? &detail->Viewport() : pipeline.GetRhinoVP());
}

inline auto screen_port_of(const ON_Viewport& viewport) -> std::optional<rhino_frame_screen_port> {
    rhino_frame_screen_port port{};
    return viewport.GetScreenPort(&port.left, &port.right, &port.bottom, &port.top, &port.near_depth, &port.far_depth) ? std::optional{port} : std::nullopt;
}

inline auto clip_planes(const CRhinoDisplayPipeline& pipeline, std::optional<const ON_Xform&> world_to_local = std::nullopt) -> ON_SimpleArray<ON_PlaneEquation> {
    const auto* const engine = pipeline.Engine();
    return engine != nullptr && engine->UseClipPlanes() ? engine->GetEnabledClipPlanes(world_to_local ? &*world_to_local : nullptr) : ON_SimpleArray<ON_PlaneEquation>{};
}

inline auto output_pass(const CRhinoDisplayPipeline& pipeline) -> bool { return pipeline.RequiresCompleteDraw() || pipeline.InViewCapture() || CRhinoPrintInfo::GetActiveDrawPrintInfo() != nullptr; }

auto for_each_member(const CRhinoObject& object, std::invocable<const CRhinoObject&> auto visit) -> void {
    const auto block =
        data::outcomes::borrowed(CRhinoInstanceObject::Cast(&object)).and_then([](const CRhinoInstanceObject& instance) static { return data::outcomes::borrowed(instance.InstanceDefinition()); });
    std::ranges::for_each(block, [&visit](const CRhinoInstanceDefinition& definition) {
        const auto member = [&definition](int index) { return data::outcomes::borrowed(definition.Object(index)); };
        std::ranges::for_each(std::views::indices(definition.ObjectCount()) | std::views::transform(member) | std::views::join, std::ref(visit));
    });
}

inline auto drawn_viewport_of(const CRhinoDisplayPipeline& pipeline) -> ON_UUID { return active_viewport_of(pipeline).transform(&CRhinoViewport::ViewportId).value_or(pipeline.VP().ViewportId()); }

auto pass_of(const CRhinoDisplayPipeline& pipeline) -> rhino_frame_pass;

auto pixel_scale_of(const CRhinoDisplayPipeline& pipeline) -> double;

auto whole_port_of(const CRhinoDisplayPipeline& pipeline, const ON_4iRect& port) -> ON_4iRect;

auto draw_clipped(CRhinoDisplayPipeline& pipeline, const Clipping& clipping, std::invocable auto drawn) -> void {
    const auto prior = Clipping::of(pipeline);
    const boost::scope::scope_exit restored{[&] noexcept { values::contain([&] { prior.apply(pipeline); }); }};
    clipping.apply(pipeline);
    std::invoke(drawn);
}

auto clip_to(CRhinoDisplayPipeline& pipeline, const ON_PlaneEquation& kept, std::invocable auto drawn) -> void {
    draw_clipped(pipeline, Clipping::of(pipeline).with(drawn_viewport_of(pipeline), kept.NegatedPlaneEquation()), std::move(drawn));
}

auto seen(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> places) -> std::vector<bool>;

auto seen(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& place) -> bool;

auto camera_distances(CRhinoDisplayPipeline& pipeline, ON_2iSize size) -> std::expected<ON_SimpleArray<float>, values::Rhino_error>;

// --- [IMAGES]

auto drawable(ON_2iSize size) -> bool;

auto rectangle_of(const rhino_region& area) -> std::expected<ON_4iRect, values::Rhino_error>;

inline auto mapped_pixel(ON_2iPoint point, ON_2iSize logical, ON_2iSize frame) -> std::optional<ON_2iPoint> {
    const auto center = [](int coordinate, int source, int target) static { return static_cast<int>(((std::int64_t{coordinate} * 2 + 1) * target) / (std::int64_t{source} * 2)); };
    return point.x >= 0 && point.x < logical.cx && point.y >= 0 && point.y < logical.cy && frame.cx > 0 && frame.cy > 0
               ? std::optional{ON_2iPoint{center(point.x, logical.cx, frame.cx), center(point.y, logical.cy, frame.cy)}}
               : std::nullopt;
}

inline auto selection_map_of(CRhinoDisplayPipeline& pipeline [[clang::lifetimebound]]) {
    return data::outcomes::require(!pipeline.GeneratingSelectionMap(), values::Rhino_error::declined).and_then([&] {
        return data::outcomes::present(pipeline.GetSelectionMap(), values::Rhino_error::declined);
    });
}

auto deliver_image(const CRhinoDib& image, const rhino_rows& receiver, std::optional<ON_2iSize> size = std::nullopt) -> std::expected<void, values::Rhino_error>;

auto draw_mask(CRhinoDisplayPipeline& pipeline, CRhinoDib& drawn, const CDisplayPipelineAttributes& attributes, ON_2iSize size, const rhino_frame_mask& request)
    -> std::expected<void, values::Rhino_error>;

// --- [CAPTURES]

auto start_render(Displays& displays, const rhino_view_capture& request) -> std::expected<rhino_handle, values::Rhino_error>;

auto read_render(const Displays& displays, const rhino_rows& receiver, rhino_handle render, rhino_view_layer layer) -> std::expected<void, values::Rhino_error>;

// --- [DRAWINGS]

auto make_pen(const rhino_pen& pen) -> std::expected<std::unique_ptr<CRhinoDisplayPen, std::constant_wrapper<CRhinoDisplayPen_Delete>>, values::Rhino_error>;

auto add_drawing(Displays& displays, const rhino_drawing& drawing) -> std::expected<rhino_handle, values::Rhino_error>;

auto draw_annotation(CRhinoDisplayPipeline& pipeline, ON_Annotation& drawn, rhino_color color, float thickness, std::optional<CRhinoCacheHandle&> cache = std::nullopt)
    -> std::expected<void, values::Rhino_error>;

auto draw(const Displays& displays, CRhinoDisplayPipeline& pipeline, rhino_handle drawing, const rhino_region& destination) -> std::expected<void, values::Rhino_error>;

auto draw(Drawing& drawing, CRhinoDisplayPipeline& pipeline, const rhino_region& destination, std::optional<int> border = std::nullopt) -> std::expected<void, values::Rhino_error>;

// --- [REGISTRATIONS]

auto register_pipeline(Displays& displays, const rhino_pipeline& pipeline, rhino_pipeline_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

auto reset_pipelines(std::optional<const CRhinoDoc&> spared = std::nullopt) -> void;

auto apply_settings(Displays& displays, const rhino_viewport_settings& settings) -> std::expected<rhino_handle, values::Rhino_error>;

auto restore_settings(const std::shared_ptr<Settings>& held) noexcept -> std::expected<void, values::Rhino_error>;

// --- [PICKS]

auto set_clipping(CRhinoPickContext& context, const CRhinoViewport& viewport) -> void;

}
