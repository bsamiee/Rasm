#pragma once

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <optional>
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

    auto follow(const Program_reads& source) -> void {
        components.insert_range(std::sorted_unique, source.components);
        measures = measures || source.measures;
        pins = pins || source.pins;
    }
};

struct Programs {
    ankerl::unordered_dense::map<std::uint64_t, Program_reads> reads;
    std::flat_set<std::uint32_t> measured;
};

// --- [SCALARS]

template <typename... Fields>
auto each_field(const auto& row, const auto& visit) -> void {
    const data::outcomes::Overloaded descend{[&visit](const data::outcomes::One_of<Fields...> auto& field) { visit(field); }, [](const auto&) static {}};
    template for (const auto& field : row) { descend(field); }
}

template <std::invocable<const rhino_scalar&> Visit>
struct Scalar_walk {
    std::reference_wrapper<const Rows> rows;
    Visit visit;
    bool follow;

    Scalar_walk(const Rows& source [[clang::lifetimebound]], Visit operation, bool linked_rows = true)
        : rows{source}, visit{std::move(operation)}, follow{linked_rows} {}

    template <typename... Nodes>
        requires(sizeof...(Nodes) > 1U)
    auto operator()(const Nodes&... nodes) const -> void {
        ((*this)(nodes), ...);
    }

    auto operator()(const std::ranges::input_range auto& nodes) const -> void { std::ranges::for_each(nodes, std::cref(*this)); }

    auto operator()(const rhino_scalar& scalar) const -> void { visit(scalar); }

    auto operator()(rhino_range scalars) const -> void { (*this)(linked(rows.get().scalars, scalars)); }

    auto operator()(const data::outcomes::One_of<rhino_graduation, rhino_stop, rhino_field> auto& row) const -> void { each_field<rhino_scalar, rhino_range>(row, *this); }

    auto operator()(const auto& row) const -> void { each_field<rhino_scalar, rhino_place, rhino_paint>(row, *this); }

    auto operator()(const rhino_path& path) const -> void { (*this)(path.curve.places, path.samples, path.spans); }

    auto operator()(const rhino_track& track) const -> void { (*this)(track.from, track.to, track.path.places, slice(rows.get().track_maps, track.mappings)); }

    auto operator()(const rhino_motion& motion) const -> void { (*this)(motion.origin, motion.spans, follow ? stated_track_of(rows, motion) : std::nullopt); }

    auto operator()(const rhino_paint& paint) const -> void { (*this)(paint.at, paint.color_components, linked(rows.get().stops, paint.stops)); }

    auto operator()(const rhino_gradient& gradient) const -> void { (*this)(gradient.from, gradient.to, gradient.repeat, linked(rows.get().stops, gradient.stops)); }

    auto operator()(const rhino_style& style) const -> void { (*this)(style.preview, style.states); }

    auto operator()(const rhino_ruler& ruler) const -> void {
        (*this)(ruler.drawn_from, ruler.drawn_to, linked(rows.get().tracks, {.first = ruler.track, .count = 1U}), linked(rows.get().graduations, ruler.graduations));
    }

    auto operator()(const rhino_label& label) const -> void { (*this)(label.at, label.along, linked(rows.get().tracks, label.track), linked(rows.get().readout_runs, label.readout)); }

    auto operator()(const rhino_inset& inset) const -> void {
        (*this)(inset.center, inset.anchor, inset.zoom, inset.radius);
        visit_source(inset, *this);
    }

    auto operator()(const rhino_inset_model& model) const -> void { (*this)(model.edge, model.minimum, model.section, model.camera_axes); }

    auto operator()(const Primitive& primitive) const -> void {
        (*this)(linked(rows.get().gradients, primitive.fill));
        primitive.shape.visit(std::cref(*this));
    }

private:
    auto linked(const auto& pool [[clang::lifetimebound]], rhino_range range) const { return slice(pool, follow ? range : rhino_range{}); }
};

template <typename Visit>
Scalar_walk(const Rows&, Visit, bool = true) -> Scalar_walk<Visit>;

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

auto same_scalar(const Rows& before, const rhino_scalar& left, const Rows& after, const rhino_scalar& right) -> bool;

auto measure_programs(Rows& rows) -> std::expected<Programs, Refusal>;

// --- [SCALARS]

inline auto digest_of(const Reader& reader, const auto& node) -> std::uint64_t {
    std::uint64_t digest = 0U;
    Scalar_walk{reader.rows(), [&](const rhino_scalar& scalar) { digest = mixed(digest, word_of(evaluate(reader, scalar))); }}(node);
    return digest;
}

}
