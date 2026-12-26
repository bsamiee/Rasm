#pragma once

#include <array>
#include <atomic>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <stop_token>
#include <utility>
#include <variant>
#include <vector>

#include "data/handles/slot_map.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/values/registrations.hpp"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/drawings.h"
#include "rhino/viewport/pipelines.h"
#include "rhino/viewport/realtime.h"

extern "C" auto CRhinoDisplayPen_Delete(CRhinoDisplayPen* _Nonnull pen) noexcept -> void;
extern "C" auto CRhino2dDisplayPath_Delete(CRhino2dDisplayPath* _Nonnull path) noexcept -> void;

namespace rhino::viewport {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DRAWINGS]

struct Bitmap {
    std::vector<std::byte> pixels;
    CRhinoCacheHandle cache{};
    std::array<CRhinoCacheHandle, 9> slices{};
    std::size_t pixel_size;
    CRhinoDisplayEngine::PixelFormat format;
    int width;
    int height;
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

    auto bitmap() const& [[clang::lifetimebound]] -> std::optional<const Bitmap&> {
        return visit(
            values::Overloaded{[](const Bitmap& image) static -> std::optional<const Bitmap&> { return image; }, [](const Path&) static -> std::optional<const Bitmap&> { return std::nullopt; }});
    }
};

// --- [REGISTRATIONS]

struct Display_registration : values::Protected_region::Retire_node {
    template <std::derived_from<Display_registration> Entry>
    static auto adopt(std::shared_ptr<Entry> registration) noexcept -> std::expected<std::shared_ptr<Entry>, values::Rhino_error> {
        return values::require(registration->callbacks.active(), values::Rhino_error::missing).transform([&registration] noexcept {
            registration->callbacks.adopt();
            registration->registered_.store(true, std::memory_order_release);
            return std::move(registration);
        });
    }

    auto active(this const auto& self) noexcept -> bool { return self.registered_.load(std::memory_order_acquire) && self.callbacks.active(); }

    static auto retire(std::shared_ptr<Display_registration> registration) noexcept -> void {
        registration->registered_.store(false, std::memory_order_release);
        values::Protected_region::end(std::move(registration));
    }

private:
    std::atomic_bool registered_{};
};

class Realtime_engine;

struct Realtime_mode final : Display_registration {
    values::Registration<rhino_realtime_callbacks> callbacks;
    rhino_realtime_hud_flags hud;
    bool fast_draw;
    bool capture_progress;
    values::Unfair_lock gate{};
    std::flat_map<std::uint32_t, std::weak_ptr<Realtime_engine>> engines{};
    std::uint64_t next{};

    Realtime_mode(values::Registration<rhino_realtime_callbacks> held, rhino_realtime_hud_flags shown, bool fast, bool captured) noexcept
        : callbacks{std::move(held)}, hud{shown}, fast_draw{fast}, capture_progress{captured} {}
};

// --- [STATE]

struct Settings;

auto restore_settings(const std::shared_ptr<Settings>& held) noexcept -> std::expected<void, values::Rhino_error>;

struct Displays {
    static constexpr std::uint32_t pool_count{4U};

    const std::stop_token closing;
    data::handles::Slot_map<std::shared_ptr<Drawing>, rhino_handle, values::Rhino_error> drawings;
    data::handles::Slot_map<std::shared_ptr<Display_registration>, rhino_handle, values::Rhino_error> registrations;
    data::handles::Slot_map<std::shared_ptr<Realtime_mode>, rhino_handle, values::Rhino_error> modes;
    data::handles::Slot_map<std::shared_ptr<Settings>, rhino_handle, values::Rhino_error> settings;

    explicit Displays(std::uint32_t first_pool, std::stop_token session = {})
        : closing{std::move(session)}, drawings{first_pool}, registrations{first_pool + 1U}, modes{first_pool + 2U}, settings{first_pool + 3U} {}

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
        return handle.pool == drawings.serial()        ? drawings.remove(handle)
               : handle.pool == registrations.serial() ? registrations.take(handle).transform(Display_registration::retire)
               : handle.pool == modes.serial()         ? modes.take(handle).transform(Display_registration::retire)
                                                       : settings.take(handle).and_then(restore_settings);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOKUPS]

inline auto viewport_of(unsigned int serial) -> std::optional<CRhinoViewport&> { return values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(serial)); }

inline auto pipeline_of(const CRhinoViewport& viewport) -> std::expected<std::reference_wrapper<CRhinoDisplayPipeline>, values::Rhino_error> {
    return values::present(viewport.DisplayPipeline(), values::Rhino_error::missing);
}

// --- [DRAWINGS]

auto make_pen(const rhino_pen& pen) -> std::expected<std::unique_ptr<CRhinoDisplayPen, std::constant_wrapper<CRhinoDisplayPen_Delete>>, values::Rhino_error>;

auto add_drawing(Displays& displays, const rhino_drawing& drawing) -> std::expected<rhino_handle, values::Rhino_error>;

auto draw(const Displays& displays, CRhinoDisplayPipeline& pipeline, rhino_handle drawing, const rhino_region& destination) -> std::expected<void, values::Rhino_error>;

auto draw(Drawing& drawing, CRhinoDisplayPipeline& pipeline, const rhino_region& destination) -> std::expected<void, values::Rhino_error>;

auto draw_framed(Drawing& drawing, CRhinoDisplayPipeline& pipeline, const rhino_region& destination, int border) -> std::expected<void, values::Rhino_error>;

// --- [REGISTRATIONS]

auto register_pipeline(Displays& displays, const rhino_pipeline& pipeline, rhino_pipeline_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

auto add_frame_start(Displays& displays, rhino_frame_start_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

auto register_mode(Displays& displays, const rhino_realtime_mode& mode, rhino_realtime_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

auto set_mode_state(const Displays& displays, rhino_handle mode, std::uint32_t instance, const rhino_realtime_state& stated) -> std::expected<void, values::Rhino_error>;

auto apply_settings(Displays& displays, const rhino_viewport_settings& settings) -> std::expected<rhino_handle, values::Rhino_error>;

}
