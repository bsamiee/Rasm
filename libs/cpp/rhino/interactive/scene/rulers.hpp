#pragma once

#include <cstdint>
#include <memory>
#include <optional>
#include <span>

#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::scene {

// --- [MODELS] ---------------------------------------------------------------------------

struct Margin {
    ON_2dPoint at;
    ON_2dVector outward;
    ON_Interval extent;
    double reach;
};

// --- [OPERATIONS] -----------------------------------------------------------------------

auto sample(const Reader& reader, const rasm_rhino_rail& rail, std::span<const double> values, std::span<ON_3dPoint> points, std::span<ON_3dVector> tangents) -> void;

auto ruler_curve_of(const Reader& reader, const rasm_rhino_ruler& ruler) -> std::unique_ptr<ON_Curve>;

auto marks_of(const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, const CRhinoDisplayPipeline& pipeline, std::span<const std::optional<ON_Interval>> spans)
    -> const Marks&;

auto margin_of(const Reader& reader, std::uint32_t primitive, const View& view, const std::optional<ON_3dPoint>& handle, double radius) -> std::optional<Margin>;

}
