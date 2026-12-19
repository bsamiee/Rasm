#pragma once

#include <array>
#include <atomic>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "data/handles/slot_map.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/values/registrations.hpp"
#include "rhino/viewport/drawings.h"
#include "rhino/viewport/frames.h"
#include "rhino/viewport/pipelines.h"
#include "rhino/viewport/realtime.h"

namespace rhino::viewport {

// --- [MODELS] --------------------------------------------------------------------------

// --- [DRAWINGS]

struct Bitmap {
    std::vector<std::byte> pixels;
    CRhinoCacheHandle cache{};
    std::array<CRhinoCacheHandle, 9> slices{};
    CRhinoDisplayEngine::PixelFormat format;
    int width;
    int height;
    int row_stride;
    bool bottom_up;
};

struct Release_pen {
    static auto operator()(CRhinoDisplayPen* _Nonnull pen) noexcept -> void;
};

struct Release_path {
    static auto operator()(CRhino2dDisplayPath* _Nonnull path) noexcept -> void;
};

struct Path {
    struct Stroke {
        std::unique_ptr<CRhinoDisplayPen, Release_pen> pen;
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

    std::unique_ptr<CRhino2dDisplayPath, Release_path> outline;
    std::optional<Stroke> stroke;
    Fill fill;
    CRhinoCacheHandle fill_cache{};
};

struct Drawing : std::variant<Bitmap, Path> {
    using variant::variant;

    auto bitmap() const& [[clang::lifetimebound]] -> std::optional<const Bitmap&> {
        return visit<std::optional<const Bitmap&>>(values::Overloaded{
            [](const Bitmap& image) static -> const Bitmap& { return image; },
            [](const Path&) static { return std::nullopt; }
        });
    }
};

// --- [PIPELINES]

struct Pipeline final : values::Protected_region::Retire_node {
    Pipeline(values::Registration<rhino_pipeline_callbacks> held, const ON_ClassId& registered, rhino_pipeline_stage_flags replaces, rhino_pipeline_stage_flags observes) noexcept
        : callbacks{std::move(held)}, identity{registered}, replaced{replaces}, observed{observes} {}

    Pipeline(const Pipeline&) = delete;
    auto operator=(const Pipeline&) -> Pipeline& = delete;
    Pipeline(Pipeline&&) = delete;
    auto operator=(Pipeline&&) -> Pipeline& = delete;

    ~Pipeline();

    values::Registration<rhino_pipeline_callbacks> callbacks;
    std::reference_wrapper<const ON_ClassId> identity;
    rhino_pipeline_stage_flags replaced;
    rhino_pipeline_stage_flags observed;
};

class Frame_start final : public CRhinoDisplayConduit, public values::Protected_region::Retire_node {
public:
    explicit Frame_start(rhino_frame_start_callbacks callbacks);

    ~Frame_start() override;

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool& terminate) -> bool override;

    values::Registration<rhino_frame_start_callbacks> registration;
    std::atomic_bool live{true};
};

// --- [REALTIME_MODES]

class Realtime_engine;

struct Realtime_mode final : values::Protected_region::Retire_node {
    Realtime_mode(values::Registration<rhino_realtime_callbacks> held, rhino_realtime_hud_flags shown, bool fast, bool captured) noexcept
        : callbacks{std::move(held)}, hud{shown}, fast_draw{fast}, capture_progress{captured} {}

    values::Registration<rhino_realtime_callbacks> callbacks;
    rhino_realtime_hud_flags hud;
    bool fast_draw;
    bool capture_progress;
    values::Unfair_lock gate{};
    std::flat_map<std::uint32_t, std::weak_ptr<Realtime_engine>> engines{};
};

// --- [VIEWPORT_SETTINGS]

struct Settings {
    explicit Settings(const ON_UUID& shown) noexcept
        : viewport{shown} {}

    Settings(const Settings&) = delete("held viewport settings restore their viewport once");
    auto operator=(const Settings&) -> Settings& = delete("held viewport settings restore their viewport once");
    Settings(Settings&&) = delete("held viewport settings restore their viewport once");
    auto operator=(Settings&&) -> Settings& = delete("held viewport settings restore their viewport once");

    ~Settings();

    auto restore() noexcept -> std::expected<void, values::Rhino_error>;

    double frame_rate{};
    ON_Xform model_pose{};
    ON_Xform marked_pose{};
    ON_UUID viewport;
    rhino_viewport_flags applied{rhino_viewport_flags_none};
    unsigned int level_of_detail{};
    int samples{};
    int mark{};
    bool downgrade{};
};

// --- [SERVICES] ------------------------------------------------------------------------

class Offscreen {
public:
    auto draw(CRhinoDoc& document,
        const CRhinoViewport& source,
        const ON_Viewport& camera,
        const CDisplayPipelineAttributes& attributes,
        std::optional<const ObjectArray&> subjects = std::nullopt,
        std::span<const ON_PlaneEquation> sections = {},
        std::optional<const rhino_frame_mask&> mask = std::nullopt) [[clang::lifetimebound]] -> std::expected<std::reference_wrapper<CRhinoDib>, values::Rhino_error>;

private:
    CRhinoViewport target_{};
    CRhinoDib bitmap_{};
    std::unique_ptr<CRhinoDisplayPipeline> pipeline_{};
};

struct Displays {
    static constexpr std::uint32_t pool_count{5U};

    explicit Displays(std::uint32_t first_pool) noexcept
        : drawings{first_pool}, pipelines{first_pool + 1U}, modes{first_pool + 2U}, settings{first_pool + 3U}, frame_starts{first_pool + 4U} {}

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
        const auto retire = [](std::shared_ptr<values::Protected_region::Retire_node> held) static noexcept { values::Protected_region::end(std::move(held)); };
        const auto end_frame_start = [&](std::shared_ptr<Frame_start> held) {
            held->live.store(false, std::memory_order_release);
            retire(std::move(held));
        };
        return handle.pool == drawings.serial()       ? drawings.remove(handle)
               : handle.pool == pipelines.serial()    ? pipelines.take(handle).transform(retire)
               : handle.pool == modes.serial()        ? modes.take(handle).transform(retire)
               : handle.pool == frame_starts.serial() ? frame_starts.take(handle).transform(end_frame_start)
                                                      : settings.take(handle).and_then([](const std::unique_ptr<Settings>& held) static noexcept { return held->restore(); });
    }

    data::handles::Slot_map<std::shared_ptr<Drawing>, rhino_handle, values::Rhino_error> drawings;
    data::handles::Slot_map<std::shared_ptr<Pipeline>, rhino_handle, values::Rhino_error> pipelines;
    data::handles::Slot_map<std::shared_ptr<Realtime_mode>, rhino_handle, values::Rhino_error> modes;
    data::handles::Slot_map<std::unique_ptr<Settings>, rhino_handle, values::Rhino_error> settings;
    data::handles::Slot_map<std::shared_ptr<Frame_start>, rhino_handle, values::Rhino_error> frame_starts;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOKUPS]

inline auto viewport_of(unsigned int serial) -> std::optional<CRhinoViewport&> { return values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(serial)); }

inline auto viewport_of(const rhino_uuid& id) -> std::expected<std::reference_wrapper<CRhinoViewport>, values::Rhino_error> {
    return values::present(CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(id)), values::Rhino_error::missing);
}

inline auto pipeline_of(const CRhinoViewport& viewport) -> std::expected<std::reference_wrapper<CRhinoDisplayPipeline>, values::Rhino_error> {
    return values::present(viewport.DisplayPipeline(), values::Rhino_error::missing);
}

// --- [DEPTH]

auto seen(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& place) -> bool;

// --- [IMAGES]

auto drawable(ON_2iSize size) -> bool;

auto capture_viewport(const CRhinoDoc& doc, const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error>;

auto deliver_image(CRhinoDib& image, const rhino_rows& receiver, std::optional<ON_2iSize> size = std::nullopt) -> std::expected<void, values::Rhino_error>;

auto draw_mask(CRhinoDisplayPipeline& pipeline, CRhinoDib& drawn, const CDisplayPipelineAttributes& attributes, ON_2iSize size, const rhino_frame_mask& request)
    -> std::expected<void, values::Rhino_error>;

// --- [DRAWINGS]

auto make_pen(const rhino_pen& pen) -> std::expected<std::unique_ptr<CRhinoDisplayPen, Release_pen>, values::Rhino_error>;

auto add_drawing(Displays& displays, const rhino_drawing& drawing) -> std::expected<rhino_handle, values::Rhino_error>;

auto draw(Displays& displays, CRhinoDisplayPipeline& pipeline, rhino_handle drawing, const rhino_region& destination) -> std::expected<void, values::Rhino_error>;

auto draw(Drawing& drawing, CRhinoDisplayPipeline& pipeline, const rhino_region& destination) -> std::expected<void, values::Rhino_error>;

auto draw_framed(Drawing& drawing, CRhinoDisplayPipeline& pipeline, const rhino_region& destination, int border) -> std::expected<void, values::Rhino_error>;

// --- [PIPELINES]

auto register_pipeline(Displays& displays, const rhino_pipeline& pipeline, rhino_pipeline_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

auto add_frame_start(Displays& displays, rhino_frame_start_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

// --- [REALTIME_MODES]

auto register_mode(Displays& displays, const rhino_realtime_mode& mode, rhino_realtime_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

auto set_mode_state(Displays& displays, rhino_handle mode, std::uint32_t instance, const rhino_realtime_state& stated) -> std::expected<void, values::Rhino_error>;

// --- [VIEWPORT_SETTINGS]

auto apply_settings(Displays& displays, const rhino_viewport_settings& settings) -> std::expected<rhino_handle, values::Rhino_error>;

}
