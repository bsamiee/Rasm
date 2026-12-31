#pragma once

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <ranges>
#include <span>
#include <utility>

#include <ankerl/unordered_dense.h>

#include "data/outcomes/overloaded.hxx"
#include "rhino/identities.h"

#include "display_lists.h"
#include "display_lists.hxx"
#include "motions.hxx"
#include "rows.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ROWS]

struct Program_reads {
    std::flat_set<std::uint32_t> parts;
    std::flat_set<std::uint32_t> components;
    std::uint64_t digest{};
    bool sights{};
    bool measures{};
    bool pins{};
    bool varies{};
};

struct Programs {
    ankerl::unordered_dense::map<std::uint64_t, Program_reads> reads;
    std::flat_set<std::uint32_t> measured;
};

// --- [SCALARS]

template <std::invocable<const rhino_scalar&> Visit>
struct Scalar_walk {
    Scalar_walk(const Rows& rows [[clang::lifetimebound]], Visit visit)
        : rows_{rows}, visit_{std::move(visit)} {}

    template <typename... Nodes>
        requires(sizeof...(Nodes) > 1U)
    auto operator()(const Nodes&... nodes) const -> void {
        ((*this)(nodes), ...);
    }

    auto operator()(const std::ranges::input_range auto& nodes) const -> void { std::ranges::for_each(nodes, std::cref(*this)); }

    auto operator()(const rhino_scalar& scalar) const -> void { visit_(scalar); }

    auto operator()(const rhino_range& scalars) const -> void { (*this)(slice(rows_.get().scalars, scalars)); }

    auto operator()(const data::outcomes::One_of<rhino_place, rhino_join, rhino_part, rhino_readout_run, rhino_state_style, rhino_sector, rhino_burst, rhino_image, rhino_track_map> auto& row) const
        -> void {
        fields_of<rhino_place, rhino_paint>(row);
    }

    auto operator()(const data::outcomes::One_of<rhino_graduation, rhino_stop, rhino_field> auto& row) const -> void { fields_of<rhino_range>(row); }

    auto operator()(const rhino_path& path) const -> void { (*this)(path.curve.places, path.samples, path.spans); }

    auto operator()(const rhino_track& track) const -> void { (*this)(track.from, track.to, track.path.places, slice(rows_.get().track_maps, track.mappings)); }

    auto operator()(const rhino_motion& motion) const -> void { (*this)(motion.origin, motion.spans, stated_track_of(rows_.get(), motion)); }

    auto operator()(const rhino_paint& paint) const -> void { (*this)(paint.at, paint.color_components, slice(rows_.get().stops, paint.stops)); }

    auto operator()(const rhino_gradient& gradient) const -> void { (*this)(gradient.from, gradient.to, gradient.repeat, slice(rows_.get().stops, gradient.stops)); }

    auto operator()(const rhino_style& style) const -> void { (*this)(style.preview, style.states); }

    auto operator()(const rhino_ruler& ruler) const -> void { (*this)(ruler.drawn_from, ruler.drawn_to, rows_.get().tracks[ruler.track], slice(rows_.get().graduations, ruler.graduations)); }

    auto operator()(const rhino_label& label) const -> void { (*this)(label.at, label.along, slice(rows_.get().tracks, label.track), slice(rows_.get().readout_runs, label.readout)); }

    auto operator()(const rhino_inset& inset) const -> void {
        (*this)(inset.center, inset.anchor, inset.zoom, inset.radius);
        visit_source(inset, *this);
    }

    auto operator()(const rhino_inset_model& model) const -> void { (*this)(model.edge, model.minimum, model.section, model.camera_axes); }

    auto operator()(const data::outcomes::One_of<rhino_geometry_primitive, rhino_shape, rhino_uuid, rhino_picture, rhino_inset_drawing, rhino_inset_texture> auto&) const -> void {}

    auto operator()(const Primitive& primitive) const -> void {
        (*this)(slice(rows_.get().gradients, primitive.fill));
        primitive.shape.visit(std::cref(*this));
    }

private:
    template <typename... Nested>
    auto fields_of(const auto& row) const -> void {
        const auto& [... fields, last] = row;
        const data::outcomes::Overloaded descend{[this](const data::outcomes::One_of<rhino_scalar, Nested...> auto& field) { (*this)(field); }, [](const auto&) static {}};
        (descend(fields), ..., descend(last));
    }

    std::reference_wrapper<const Rows> rows_;
    Visit visit_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOTIONS]

auto evaluate(const Reader& reader, const rhino_scalar& scalar) noexcept [[clang::nonallocating]] -> double;

auto place_of(const Reader& reader, const rhino_place& place) -> ON_3dPoint;

// --- [ROWS]

inline auto places_of(Reader reader, rhino_range places) {
    const std::span<const rhino_scalar> scalars = slice(reader.rows().scalars, places);
    return std::views::indices(places.count / coordinates) | std::views::transform([reader, scalars](std::uint32_t index) {
        const std::uint32_t first = index * coordinates;
        return place_of(reader, rhino_place{.x = scalars[first], .y = scalars[first + 1U], .z = scalars[first + 2U]});
    });
}

auto same_program(const Rows& before, rhino_range left, const Rows& after, rhino_range right) -> bool;

auto measure_programs(Rows& rows) -> std::expected<Programs, Refusal>;

// --- [SCALARS]

template <typename Visit>
Scalar_walk(const Rows&, Visit) -> Scalar_walk<Visit>;

inline auto digest_of(const Reader& reader, const auto& node) -> std::uint64_t {
    std::uint64_t digest = 0U;
    Scalar_walk{reader.rows(), [&](const rhino_scalar& scalar) { digest = mixed(digest, std::bit_cast<std::uint64_t>(evaluate(reader, scalar))); }}(node);
    return digest;
}

}
