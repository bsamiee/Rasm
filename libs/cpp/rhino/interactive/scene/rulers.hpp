#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <span>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"

namespace rhino::interactive::scene {

// --- [MODELS] --------------------------------------------------------------------------

struct Margin {
    ON_2dPoint at;
    ON_2dVector outward;
    ON_Interval extent;
    double reach;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto sample(const Reader& reader, std::uint32_t rail, std::span<const double> values, std::span<ON_3dPoint> points, std::span<ON_3dVector> tangents) -> void;

auto track_of(const Reader& reader [[clang::lifetimebound]], std::uint32_t index) -> std::optional<const Track&>;

auto point_of(const Track& track, double value) -> std::optional<ON_3dPoint>;

auto ruler_curve_of(const Reader& reader, const rhino_ruler& ruler, const Track& track) -> std::unique_ptr<ON_Curve>;

auto rung_of(const Reader& reader, const rhino_ruler& ruler, const rhino_graduation& graduation) -> std::function<std::optional<double>(double)>;

auto marks_of(const Reader& reader [[clang::lifetimebound]], std::uint32_t primitive, const View& view, const CRhinoDisplayPipeline& pipeline) -> const Marks&;

auto screen_rate(const ON_Xform& device, const ON_3dPoint& point, const ON_3dPoint& screen, const ON_3dVector& direction) -> ON_2dVector;

auto margin_of(const Reader& reader, std::uint32_t primitive, const View& view) -> std::optional<Margin>;

}
