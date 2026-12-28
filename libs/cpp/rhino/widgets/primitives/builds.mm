#include "builds.hpp"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "bounds.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "fills.hpp"
#include "primitives.hpp"
#include "rhino/arguments.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/motion/motions.hpp"
#include "rhino/widgets/motion/rails.hpp"
#include "rhino/widgets/motion/scalars.hpp"
#include "rulers.hpp"
#include "shapes.hpp"
#include "solids.hpp"
#include "strokes.hpp"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CURVES]

namespace {

auto samples_of(const Reader& reader, const rhino_path& path) {
    const std::span<const rhino_scalar> samples = slice(reader.rows().scalars, path.samples);
    const std::span<const rhino_scalar> spans = slice(reader.rows().scalars, path.spans);
    const auto value = [&](const rhino_scalar& scalar) noexcept { return evaluate(reader, scalar); };
    const ON_Interval abscissa{value(spans[0]), value(spans[1])};
    const ON_Interval ordinate{value(spans[2]), value(spans[3])};
    const auto last = static_cast<double>(samples.size() - 1U);
    return std::views::indices(samples.size()) | std::views::transform([&reader, samples, abscissa, ordinate, last](std::size_t index) {
        return ON_3dPoint{abscissa.ParameterAt(static_cast<double>(index) / last), ordinate.ParameterAt(evaluate(reader, samples[index])), 0.0};
    });
}

}

// --- [BUILDS]

namespace {

auto build_sector(const Reader& reader, const rhino_sector& sector) -> Primitive_cache {
    const auto [inner, outer] = std::ranges::minmax({evaluate(reader, sector.inner), evaluate(reader, sector.outer)});
    const double from = evaluate(reader, sector.from);
    const double to = evaluate(reader, sector.to);
    const ON_Plane plane = frame_at(reader, sector.plane, sector.origin);
    const double sweep = std::abs(to - from);
    const bool full = sweep >= ON_2PI || equal(sweep, ON_2PI);
    const double start = std::remainder(from, ON_2PI);
    const double span = full ? ON_2PI : sweep;
    const ON_Interval angles = from <= to ? ON_Interval{start, start + span} : ON_Interval{start - span, start};
    const auto arc_at = [&](double radius) { return std::make_unique<ON_ArcCurve>(ON_Arc{ON_Circle{plane, radius}, angles}); };
    const auto arc = [&] {
        std::unique_ptr<ON_Curve> curve = arc_at(outer);
        const bool directed = from <= to || curve->Reverse();
        return Primitive_cache{.strokes = gathered(stroke_of(directed ? std::move(curve) : nullptr, heads_of(sector.start_arrow, sector.end_arrow)))};
    };
    const auto region = [&] {
        std::unique_ptr<ON_Curve> hub = inner > 0.0 ? arc_at(inner) : nullptr;
        const auto wedge = [&] {
            auto boundary = std::make_unique<ON_PolyCurve>();
            const auto append = [&](std::unique_ptr<ON_Curve> curve) { return boundary->Append(curve.get()) && curve.release() != nullptr; };
            const auto reach = [&](const ON_3dPoint& end) { return append(std::make_unique<ON_LineCurve>(boundary->PointAtEnd(), end)); };
            const bool found = append(arc_at(outer)) && reach(hub ? hub->PointAtEnd() : plane.origin) && (!hub || (hub->Reverse() && append(std::move(hub)))) && reach(boundary->PointAtStart());
            return gathered(stroke_of(found ? std::move(boundary) : nullptr));
        };
        auto loops = full ? gathered(stroke_of(arc_at(outer)), stroke_of(std::move(hub))) : wedge();
        auto hatched = fill_of(plane, loops);
        return Primitive_cache{.strokes = std::move(loops), .fill = std::move(hatched)};
    };
    const bool useful = ON_IsValidPositiveNumber(outer) && ON_IsValid(inner) && ON_IsValid(from) && ON_IsValid(to) && angles.IsIncreasing();
    return !useful ? Primitive_cache{} : equal(outer, inner) ? arc() : region();
}

auto build_path(const Reader& reader, const rhino_path& path) -> Primitive_cache {
    auto curve = path.places.count > 0U ? curve_through(places_of(reader, path.places), path.degree, path.flags) : curve_through(samples_of(reader, path), path.degree, path.flags);
    return outlined(stroke_of(std::move(curve), heads_of(path.start_arrow, path.end_arrow)));
}

auto cache_of(const Reader& reader, const Primitive& row) -> Primitive_cache {
    return row.shape.visit(Overloaded{
        [&](const rhino_geometry_primitive& geometry) { return build_geometry(reader, geometry); },
        [&](const rhino_sector& sector) { return build_sector(reader, sector); },
        [&](const rhino_path& path) { return build_path(reader, path); },
        [&reader](const rhino_ruler& ruler) {
            const auto track = track_of(reader, ruler.rail);
            return Primitive_cache{.strokes = gathered(stroke_of(track ? ruler_curve_of(reader, ruler, *track) : nullptr))};
        },
        [](const rhino_shape& shape) static { return build_shape(shape); },
        [&](const rhino_place& point) { return Primitive_cache{.anchor = place_of(reader, point)}; },
        [&](const values::One_of<rhino_label, rhino_burst> auto& anchored) { return Primitive_cache{.anchor = place_of(reader, anchored.at)}; },
        [&](const rhino_image& image) { return Primitive_cache{.anchor = place_of(reader, image.at), .image_half = 0.5 * ON_2dVector{evaluate(reader, image.width), evaluate(reader, image.height)}}; },
        [&](const rhino_inset& inset) {
            const auto places = places_of(reader, inset.anchor);
            return Primitive_cache{.anchor = places.empty() ? place_of(reader, inset.center) : places.front()};
        },
        [](const values::One_of<rhino_uuid, rhino_field, Aperture_marker> auto&) static { return Primitive_cache{}; }
    });
}

auto extent_of(const Reader& reader, std::uint32_t primitive, const Primitive_cache& built) -> ON_BoundingBox {
    const auto stated =
        as<rhino_geometry_primitive>(reader.rows().primitives[primitive])
            .transform([&reader](const rhino_geometry_primitive& geometry) { return reader.rows().geometries[geometry.geometry].visit([](const auto& held) static { return held->BoundingBox(); }); })
            .value_or(built.anchor.IsValid() ? ON_BoundingBox{built.anchor, built.anchor} : ON_BoundingBox::EmptyBoundingBox);
    const auto filled = borrowed(built.fill.get()).transform([](const ON_Hatch& hatch) static { return hatch.BoundingBox(); });
    return std::ranges::fold_left(built.strokes | std::views::transform(&Stroke::bounds), united(stated, filled.value_or(ON_BoundingBox::EmptyBoundingBox)), united);
}

}

auto Primitive_cache::image_box(const ON_Xform& screen, double dpi) const -> ON_BoundingBox {
    return image_half
        .and_then([&](const ON_2dVector& extent) {
            const ON_2dVector half = dpi * extent;
            return screen_point(screen, anchor).transform([&](const ON_2dPoint& center) { return ON_BoundingBox{center - half, center + half}; });
        })
        .value_or(ON_BoundingBox::EmptyBoundingBox);
}

auto build(const Reader& reader, std::uint32_t primitive) -> const Primitive_cache& {
    Primitive_cache& held = reader.cache(primitive);
    const Primitive_key key{.defined = reader.list().defined, .values = digest_of(reader, reader.rows().primitives[primitive]), .primitive = primitive};
    const auto rebuilt = [&] -> const Primitive_cache& {
        const Primitive& stated = reader.rows().primitives[primitive];
        Primitive_cache built = cache_of(reader, stated);
        const auto hatch_pattern = [&] {
            ON_HatchLine line;
            line.SetAngleRadians(stated.hatch_angle);
            line.SetOffset(ON_2dVector::YAxis);
            auto pattern = std::make_unique<ON_HatchPattern>();
            pattern->SetFillType(ON_HatchPattern::HatchFillType::Lines);
            pattern->AddHatchLine(line);
            return pattern;
        };
        built.gradient = gradient_of(reader, stated.fill).or_else([&] { return built.fill ? gradient_of(*built.fill) : std::nullopt; });
        built.hatch = built.fill && stated.hatch_pitch > 0.0 ? hatch_pattern() : nullptr;
        built.bounds = extent_of(reader, primitive, built);
        built.marks = std::move(held.marks);
        built.text = std::move(held.text);
        built.capture = as<rhino_inset>(stated) ? std::move(held.capture) : nullptr;
        built.key = key;
        held = std::move(built);
        return held;
    };
    return held.key == key ? held : rebuilt();
}

}
