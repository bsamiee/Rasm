#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <stop_token>
#include <utility>
#include <variant>
#include <vector>

#include "captures.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "drawings.h"
#include "pipelines.h"
#include "rhino/arguments.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/registrations.hpp"
#include "rhino/slot_map.hpp"
#include "settings.h"

extern "C" auto CRhinoDisplayPen_Delete(CRhinoDisplayPen* _Nonnull pen) noexcept -> void;
extern "C" auto CRhino2dDisplayPath_Delete(CRhino2dDisplayPath* _Nonnull path) noexcept -> void;

namespace rhino::viewport {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DRAWINGS]

struct Bitmap {
    std::vector<std::byte> pixels;
    CRhinoCacheHandle cache{};
    std::array<CRhinoCacheHandle, 9> slices{};
    rhino_pixel_format format;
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
        return visit(data::outcomes::Overloaded{
            [](const Bitmap& image) static -> std::optional<const Bitmap&> { return image; }, [](const Path&) static -> std::optional<const Bitmap&> { return std::nullopt; }
        });
    }
};

// --- [STATE]

struct Settings;

auto restore_settings(const std::shared_ptr<Settings>& held) noexcept -> std::expected<void, values::Rhino_error>;

struct Displays {
    static constexpr std::uint32_t pool_count{3U};

    const std::stop_token closing;
    values::Slot_map<std::shared_ptr<Drawing>> drawings;
    values::Slot_map<std::shared_ptr<values::Live_registration>> registrations;
    values::Slot_map<std::shared_ptr<Settings>> settings;

    explicit Displays(std::uint32_t first_pool, std::stop_token session = {})
        : closing{std::move(session)}, drawings{first_pool}, registrations{first_pool + 1U}, settings{first_pool + 2U} {}

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
        return handle.pool == drawings.serial()        ? drawings.remove(handle)
               : handle.pool == registrations.serial() ? registrations.take(handle).transform(values::Live_registration::retire)
                                                       : settings.take(handle).and_then(restore_settings);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOKUPS]

inline auto viewport_of(unsigned int serial) -> std::optional<CRhinoViewport&> { return data::outcomes::borrowed(CRhinoViewport::FromRuntimeSerialNumber(serial)); }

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

auto reset_pipelines(std::optional<const CRhinoDoc&> spared = std::nullopt) -> void;

auto apply_settings(Displays& displays, const rhino_viewport_settings& settings) -> std::expected<rhino_handle, values::Rhino_error>;

}
