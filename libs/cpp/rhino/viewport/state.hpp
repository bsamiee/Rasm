#pragma once

#include <magic_enum/magic_enum.hpp>

#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <utility>
#include <variant>
#include <vector>

#include "data/handles/pool.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"
#include "rhino/values/registrations.hpp"
#include "rhino/values/retirement.hpp"
#include "rhino/viewport/drawings/bitmaps.h"
#include "rhino/viewport/drawings/paths.h"
#include "rhino/viewport/drawings/pens.hpp"
#include "rhino/viewport/pipelines/realtime.h"
#include "rhino/viewport/pipelines/registrations.h"
#include "rhino/viewport/pipelines/settings.h"

namespace rhino::viewport {

// --- [MODELS] --------------------------------------------------------------------------

// --- [DRAWINGS]

struct Bitmap {
    std::vector<std::byte> pixels;
    CRhinoCacheHandle cache{};
    CRhinoDisplayEngine::PixelFormat format;
    int width;
    int height;
    int row_stride;
    bool bottom_up;
};

struct Release_path {
    static auto operator()(CRhino2dDisplayPath* _Nonnull path) noexcept -> void;
};

struct Path {
    struct Stroke {
        std::unique_ptr<CRhinoDisplayPen, Release_pen> pen;
        CRhinoCacheHandle cache{};
    };

    struct Color {
        std::int32_t argb;
        CRhinoCacheHandle cache{};
    };

    struct Gradient {
        std::vector<std::int32_t> colors;
        std::vector<double> stops;
        ON_3dPoint from;
        ON_3dPoint to;
        float repeat;
        bool linear;
        CRhinoCacheHandle cache{};
    };

    struct Texture {
        std::unique_ptr<CRhinoDib> image;
        ON_Xform placement;
        float opacity;
    };

    struct Fill : std::variant<std::monostate, Color, Gradient, Texture> {
        using variant::variant;
    };

    std::unique_ptr<CRhino2dDisplayPath, Release_path> outline;
    std::optional<Stroke> stroke;
    Fill fill;
};

struct Drawing : std::variant<Bitmap, Path> {
    using variant::variant;
};

// --- [PIPELINES]

struct Pipeline final : values::Protected_region::Retire_node {
    Pipeline(values::Registration<rasm_rhino_pipeline_callbacks> held, const ON_ClassId& registered, rasm_rhino_pipeline_stages replaces, rasm_rhino_pipeline_stages observes) noexcept
        : callbacks{std::move(held)}, identity{registered}, replaced{replaces}, observed{observes} {}

    ~Pipeline();

    values::Registration<rasm_rhino_pipeline_callbacks> callbacks;
    std::reference_wrapper<const ON_ClassId> identity;
    rasm_rhino_pipeline_stages replaced;
    rasm_rhino_pipeline_stages observed;
};

// --- [REALTIME_MODES]

class Realtime_engine;

struct Realtime_mode final : values::Protected_region::Retire_node {
    Realtime_mode(values::Registration<rasm_rhino_realtime_callbacks> held, rasm_rhino_realtime_hud_flags shown, bool fast, bool captured) noexcept
        : callbacks{std::move(held)}, hud{shown}, fast_draw{fast}, capture_progress{captured} {}

    values::Registration<rasm_rhino_realtime_callbacks> callbacks;
    rasm_rhino_realtime_hud_flags hud;
    bool fast_draw;
    bool capture_progress;
    values::Unfair_lock gate{};
    std::flat_map<std::uint32_t, std::weak_ptr<Realtime_engine>> engines{};
};

// --- [VIEWPORT_SETTINGS]

struct Settings {
    explicit Settings(const ON_UUID& shown) noexcept
        : viewport{shown} {}

    Settings(Settings&&) = delete("held viewport settings restore their viewport once");
    auto operator=(Settings&&) -> Settings& = delete("held viewport settings restore their viewport once");

    ~Settings();

    ON_UUID viewport;
    rasm_rhino_viewport_flags applied{rasm_rhino_viewport_flags_none};
    int samples{};
    int mark{};
    ON_Xform model_pose{};
    ON_Xform marked_pose{};
};

// --- [SERVICES] ------------------------------------------------------------------------

struct State {
    static constexpr std::uint32_t pool_count{4U};

    explicit State(std::uint32_t first_pool) noexcept
        : drawings{first_pool}, pipelines{first_pool + 1U}, modes{first_pool + 2U}, settings{first_pool + 3U} {}

    auto release(rasm_rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
        const auto retire = [](std::shared_ptr<values::Protected_region::Retire_node> held) static noexcept { values::Protected_region::end(std::move(held)); };
        return handle.pool == drawings.serial()    ? drawings.remove(handle)
               : handle.pool == pipelines.serial() ? pipelines.take(handle).transform(retire)
               : handle.pool == modes.serial()     ? modes.take(handle).transform(retire)
                                                   : settings.remove(handle);
    }

    data::handles::Pool<Drawing, rasm_rhino_handle, values::Rhino_error> drawings;
    data::handles::Pool<std::shared_ptr<Pipeline>, rasm_rhino_handle, values::Rhino_error> pipelines;
    data::handles::Pool<std::shared_ptr<Realtime_mode>, rasm_rhino_handle, values::Rhino_error> modes;
    data::handles::Pool<std::unique_ptr<Settings>, rasm_rhino_handle, values::Rhino_error> settings;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DRAWINGS]

auto bitmap_of(const rasm_rhino_pixels& pixels) -> std::expected<Drawing, values::Rhino_error>;

auto path_of(decltype(State::drawings)& drawings, const rasm_rhino_path_drawing& path) -> std::expected<Drawing, values::Rhino_error>;

auto draw(Bitmap& bitmap, CRhinoDisplayPipeline& pipeline, const rasm_rhino_region& destination) -> std::expected<void, values::Rhino_error>;

auto draw(Path& path, CRhinoDisplayPipeline& pipeline, const rasm_rhino_region& destination) -> std::expected<void, values::Rhino_error>;

inline auto add_drawing(State& state, const rasm_rhino_drawing& drawing) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    return state.drawings.add([&](rasm_rhino_handle) {
        return values::visit_enumerator(drawing.kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rasm_rhino_drawing_kind_bitmap>) -> std::expected<Drawing, values::Rhino_error> { return bitmap_of(drawing.data.bitmap); },
                [&](magic_enum::enum_constant<rasm_rhino_drawing_kind_path>) -> std::expected<Drawing, values::Rhino_error> { return path_of(state.drawings, drawing.data.path); }
            });
    });
}

inline auto draw(State& state, CRhinoDisplayPipeline& pipeline, rasm_rhino_handle drawing, const rasm_rhino_region& destination) -> std::expected<void, values::Rhino_error> {
    return state.drawings.find(drawing).and_then([&](Drawing& found) { return found.visit([&](auto& held) { return draw(held, pipeline, destination); }); });
}

// --- [PIPELINES]

auto register_pipeline(State& state, const rasm_rhino_pipeline& pipeline, rasm_rhino_pipeline_callbacks callbacks) -> std::expected<rasm_rhino_handle, values::Rhino_error>;

// --- [REALTIME_MODES]

auto register_mode(State& state, const rasm_rhino_realtime_mode& mode, rasm_rhino_realtime_callbacks callbacks) -> std::expected<rasm_rhino_handle, values::Rhino_error>;

auto set_mode_state(State& state, rasm_rhino_handle mode, std::uint32_t instance, const rasm_rhino_realtime_state& stated) -> std::expected<void, values::Rhino_error>;

// --- [VIEWPORT_SETTINGS]

auto apply_settings(State& state, const rasm_rhino_viewport_settings& settings) -> std::expected<rasm_rhino_handle, values::Rhino_error>;

}
