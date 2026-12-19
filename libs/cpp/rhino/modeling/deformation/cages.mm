#include "rhino/modeling/deformation/cages.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"

namespace rhino::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto axes = std::array{0, 1, 2};
constexpr std::size_t coordinates_per_point = sizeof(ON_4dPoint) / sizeof(double);

// --- [MODELS] --------------------------------------------------------------------------

struct Lattice {
    rhino_cage dimensions;
    std::span<const double> points;
    std::vector<double> knots;
    std::array<std::size_t, axes.size() + 1U> offsets;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DIMENSIONS]

auto counts_of(const ON_NurbsCage& cage) -> std::array<int, 3> { return {cage.CVCount(0), cage.CVCount(1), cage.CVCount(2)}; }

auto capacity_of(std::array<int, 3> counts) -> std::expected<int, values::Rhino_error> { return values::product_of(counts, int{coordinates_per_point}); }

auto knot_offsets(const rhino_cage& dimensions) -> std::array<std::size_t, axes.size() + 1U> {
    const auto counts = std::views::zip_transform([](int order, int count) static { return static_cast<std::size_t>(ON_KnotCount(order, count)); }, dimensions.order, dimensions.cv_count);
    std::array<std::size_t, axes.size() + 1U> offsets{};
    std::inclusive_scan(counts.begin(), counts.end(), std::span{offsets}.last(axes.size()).begin());
    return offsets;
}

auto indices_of(const std::array<int, 3>& counts) {
    const auto& [r, s, t] = counts;
    return std::views::indices(r * s * t) | std::views::transform([s, t](int index) { return std::array{index / (s * t), index / t % s, index % t}; });
}

auto grid_point(const ON_NurbsCage& cage, std::array<int, 3> at) -> ON_4dPoint {
    ON_4dPoint point{ON_4dPoint::Nan};
    return cage.GetCV(at[0], at[1], at[2], point) ? point : ON_4dPoint::Nan;
}

auto check_dimensions(const rhino_cage& dimensions) -> std::expected<int, values::Rhino_error> {
    const auto counts = std::to_array(dimensions.cv_count);
    const auto frame = std::bit_cast<ON_Xform>(dimensions.unit_to_world);
    return capacity_of(counts).and_then([&](int capacity) {
        return values::require(
            std::ranges::min(dimensions.order) >= 2 && std::ranges::equal(dimensions.order, counts, std::ranges::less_equal{}) && frame.IsValid() && frame.IsAffine(), values::Rhino_error::invalid)
            .transform([capacity] { return capacity; });
    });
}

auto description_of(const ON_NurbsCage& cage, std::optional<const ON_Xform&> world_to_parameter) -> rhino_cage {
    const auto counts = counts_of(cage);
    const std::array domains{cage.Domain(0), cage.Domain(1), cage.Domain(2)};
    const auto invert = [](ON_Xform candidate) static { return candidate.Invert() ? std::optional{candidate} : std::nullopt; };
    const auto derived_xform = [&] -> std::optional<ON_Xform> {
        ON_Xform xform;
        return ON_GetCageXform(cage, xform) ? invert(xform) : std::nullopt;
    };
    const auto parameter_to_world = world_to_parameter.and_then(invert).or_else(derived_xform);
    const auto grid_frame = [&] {
        const ON_3dPoint origin{grid_point(cage, {0, 0, 0})};
        const auto end = [&](std::array<int, 3> last) { return ON_3dPoint{grid_point(cage, last)} - origin; };
        return ON_Xform{origin, end({counts[0] - 1, 0, 0}), end({0, counts[1] - 1, 0}), end({0, 0, counts[2] - 1})};
    };
    const auto rest_frame = [&](const ON_Xform& rest) {
        const auto shift = ON_Xform::TranslationTransformation(domains[0].Min(), domains[1].Min(), domains[2].Min());
        return rest * shift * ON_Xform::DiagonalTransformation(domains[0].Length(), domains[1].Length(), domains[2].Length());
    };
    return {
        .unit_to_world = std::bit_cast<rhino_xform>(parameter_to_world ? rest_frame(*parameter_to_world) : grid_frame()),
        .order = {cage.Order(0), cage.Order(1), cage.Order(2)},
        .cv_count = {counts[0], counts[1], counts[2]},
        .rational = cage.IsRational(),
        .reserved = {}
    };
}

// --- [LATTICES]

auto rationality(std::span<const double> points) -> std::expected<bool, values::Rhino_error> {
    const auto controls = std::views::stride(std::views::indices(points.size()), coordinates_per_point)
                          | std::views::transform([points](std::size_t first) { return points.subspan(first, std::min(coordinates_per_point, points.size() - first)); });
    return std::ranges::fold_left(controls, std::expected<bool, values::Rhino_error>{false}, [](auto held, const auto& control) {
        return held.and_then([&](bool rational) {
            const double weight = control.back();
            return values::require(!std::equal_to{}(weight, 0.0) && std::ranges::all_of(control, [](double coordinate) static { return ON_IS_VALID(coordinate); }), values::Rhino_error::invalid)
                .transform([&] { return rational || !std::equal_to{}(weight, 1.0); });
        });
    });
}

auto lattice_of(const rhino_cage& dimensions, int capacity, std::span<const double> points, std::span<const double> knots) -> std::expected<Lattice, values::Rhino_error> {
    const auto offsets = knot_offsets(dimensions);
    const auto order = std::to_array(dimensions.order);
    const auto counts = std::to_array(dimensions.cv_count);
    return values::require(std::cmp_equal(points.size(), capacity) && (knots.empty() || knots.size() == offsets.back()), values::Rhino_error::mismatched)
        .and_then([&] { return rationality(points); })
        .and_then([&](bool rational) {
            Lattice lattice{.dimensions = dimensions, .points = points, .knots{std::from_range, knots}, .offsets = offsets};
            lattice.knots.resize(offsets.back());
            lattice.dimensions.rational = dimensions.rational || rational;
            const auto valid_axis = [&](std::size_t axis) {
                auto* const along = std::span{lattice.knots}.subspan(offsets[axis]).data();
                const bool valid = knots.empty() ? ON_MakeClampedUniformKnotVector(order[axis], counts[axis], along) && ON_SetKnotVectorDomain(order[axis], counts[axis], along, 0.0, 1.0)
                                                 : ON_IsValidKnotVector(order[axis], counts[axis], along);
                return values::require(valid, values::Rhino_error::invalid);
            };
            return values::each(std::views::indices(axes.size()), valid_axis).transform([&] { return std::move(lattice); });
        });
}

auto write_lattice(ON_NurbsCage& cage, const Lattice& lattice) -> std::expected<void, values::Rhino_error> {
    const auto [order0, order1, order2] = std::to_array(lattice.dimensions.order);
    const auto counts = std::to_array(lattice.dimensions.cv_count);
    return values::require(cage.Create(3, lattice.dimensions.rational, order0, order1, order2, counts[0], counts[1], counts[2]), values::Rhino_error::out_of_memory)
        .and_then([&] {
            return values::each(std::views::enumerate(indices_of(counts)), [&](const auto& row) {
                const auto& [index, at] = row;
                const auto [r, s, t] = at;
                const auto point = lattice.points.subspan(static_cast<std::size_t>(index) * coordinates_per_point);
                return values::require(cage.SetCV(r, s, t, ON::homogeneous_rational, point.data()), values::Rhino_error::failed);
            });
        })
        .transform([&] {
            std::ranges::for_each(std::views::zip(std::span{cage.m_knot}, lattice.offsets, lattice.offsets | std::views::drop(1)), [&](const auto& axis) {
                const auto& [knots, first, last] = axis;
                std::ranges::copy(std::span{lattice.knots}.subspan(first, last - first), knots);
            });
        });
}

auto read_cage(const ON_NurbsCage& cage, rhino_cage description, ON_SimpleArray<double>& coordinates, ON_SimpleArray<double>& knots) -> std::expected<rhino_cage, values::Rhino_error> {
    const auto counts = counts_of(cage);
    return capacity_of(counts).and_then([&](int capacity) {
        ON_SimpleArray<double> points;
        ON_SimpleArray<double> parameters;
        const auto spaced = axes | std::views::transform([&cage](int axis) { return static_cast<std::size_t>(cage.KnotCount(axis)); });
        return values::require(points.Reserve(static_cast<std::size_t>(capacity)) && parameters.Reserve(std::ranges::fold_left(spaced, 0UZ, std::plus{})), values::Rhino_error::out_of_memory)
            .and_then([&] {
                points.SetCount(capacity);
                const auto read = std::views::counted(points.Array(), capacity);
                return values::each(std::views::enumerate(indices_of(counts)), [&](const auto& row) {
                    const auto& [index, at] = row;
                    const auto [r, s, t] = at;
                    return values::require(cage.GetCV(r, s, t, ON::homogeneous_rational, read.subspan(static_cast<std::size_t>(index) * coordinates_per_point).data()), values::Rhino_error::failed);
                });
            })
            .transform([&] {
                std::ranges::for_each(std::views::zip(axes, std::span{cage.m_knot}), [&](const auto& axis) { parameters.Append(cage.KnotCount(std::get<0>(axis)), std::get<1>(axis)); });
                coordinates = std::move(points);
                knots = std::move(parameters);
                return description;
            });
    });
}

auto refine(const Lattice& lattice, std::size_t axis, double knot, int multiplicity, ON_SimpleArray<double>& coordinates, ON_SimpleArray<double>& knots)
    -> std::expected<rhino_cage, values::Rhino_error> {
    const auto& offsets = lattice.offsets;
    const auto along = std::span{lattice.knots}.subspan(offsets[axis], offsets[axis + 1U] - offsets[axis]);
    const auto counts = std::to_array(lattice.dimensions.cv_count);
    const int order = std::to_array(lattice.dimensions.order)[axis];
    const int count = counts[axis];
    const ON_Interval domain{along[static_cast<std::size_t>(order) - 2U], along[static_cast<std::size_t>(count) - 1U]};
    return values::require(domain.Includes(knot, true) && multiplicity > 0 && multiplicity < order, values::Rhino_error::out_of_range).and_then([&] {
        const int needed = std::max(multiplicity - static_cast<int>(std::ranges::count(along, knot)), 0);
        auto dimensions = lattice.dimensions;
        std::span{dimensions.cv_count}[axis] += needed;
        const auto publish = [&](ON_SimpleArray<double> points, ON_SimpleArray<double> parameters) {
            coordinates = std::move(points);
            knots = std::move(parameters);
            return dimensions;
        };
        const auto insert = [&] {
            auto reserved = counts;
            reserved[axis] += multiplicity;
            return capacity_of(reserved).and_then([&](int capacity) {
                const auto stride = static_cast<std::size_t>(std::ranges::fold_left(counts | std::views::drop(axis + 1U), static_cast<int>(coordinates_per_point), std::multiplies{}));
                const auto width = lattice.points.size() / static_cast<std::size_t>(count);
                const auto prefixes = width / stride;
                const auto slabs = [&](int length) {
                    const auto rows = static_cast<std::size_t>(length);
                    return std::views::indices(prefixes * rows) | std::views::transform([=](std::size_t at) {
                        const auto prefix = at / rows;
                        const auto row = at % rows;
                        return std::array{(prefix * rows + row) * stride, (row * prefixes + prefix) * stride};
                    });
                };
                ON_SimpleArray<double> across;
                ON_SimpleArray<double> parameters;
                return values::require(
                    across.Reserve(static_cast<std::size_t>(capacity)) && parameters.Reserve(lattice.knots.size() + static_cast<std::size_t>(needed)), values::Rhino_error::out_of_memory)
                    .and_then([&] {
                        auto storage = std::views::counted(across.Array(), capacity);
                        const auto copy_direct = [&] { std::ranges::copy(lattice.points, storage.begin()); };
                        const auto scatter = [&] {
                            std::ranges::for_each(slabs(count), [&](const auto& at) {
                                const auto [linear, grouped] = at;
                                std::ranges::copy(lattice.points.subspan(linear, stride), storage.subspan(grouped).begin());
                            });
                        };
                        prefixes == 1U ? copy_direct() : scatter();
                        std::vector<double> inserted(along.size() + static_cast<std::size_t>(multiplicity));
                        std::ranges::copy(along, inserted.begin());
                        const auto span = static_cast<int>(width);
                        return values::require(ON_InsertKnot(knot, multiplicity, span, order, count, span, storage.data(), inserted.data(), nullptr) == needed, values::Rhino_error::declined)
                            .and_then([&] {
                                across.SetCount(span * (count + needed));
                                return rationality(storage.first(across.UnsignedCount()));
                            })
                            .and_then([&](bool rational) -> std::expected<rhino_cage, values::Rhino_error> {
                                dimensions.rational = dimensions.rational || rational;
                                parameters.Append(static_cast<int>(offsets[axis]), lattice.knots.data());
                                parameters.Append(static_cast<int>(along.size()) + needed, inserted.data());
                                parameters.Append(static_cast<int>(offsets.back() - offsets[axis + 1U]), std::span{lattice.knots}.subspan(offsets[axis + 1U]).data());
                                const auto gather = [&] {
                                    ON_SimpleArray<double> points;
                                    return values::require(points.Reserve(across.UnsignedCount()), values::Rhino_error::out_of_memory).transform([&] {
                                        points.SetCount(across.Count());
                                        const auto rows = std::views::counted(points.Array(), points.Count());
                                        std::ranges::for_each(slabs(count + needed), [&](const auto& at) {
                                            const auto [linear, grouped] = at;
                                            std::ranges::copy(storage.subspan(grouped, stride), rows.subspan(linear).begin());
                                        });
                                        return publish(std::move(points), std::move(parameters));
                                    });
                                };
                                return prefixes == 1U ? std::expected<rhino_cage, values::Rhino_error>{publish(std::move(across), std::move(parameters))} : gather();
                            });
                    });
            });
        };
        return needed == 0 ? values::build_from(publish, values::simple_array_of(lattice.points), values::simple_array_of(lattice.knots)) : insert();
    });
}

// --- [VOLUMES]

auto write_localizers(std::span<const std::reference_wrapper<const ON_Localizer>> rows) -> std::expected<ON_SimpleArray<std::uint8_t>, values::Rhino_error> {
    if (rows.empty()) {
        return ON_SimpleArray<std::uint8_t>{};
    }
    ON_Write3dmBufferArchive archive{0U, 0U, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
    return values::bounded_count<int>(rows.size())
        .and_then([&](int count) { return values::require(archive.WriteInt(count), values::Rhino_error::failed); })
        .and_then([&] { return values::each(rows, [&](const ON_Localizer& row) { return values::require(row.Write(archive), values::Rhino_error::failed); }); })
        .and_then([&] { return values::elements_of(static_cast<const std::uint8_t*>(archive.Buffer()), archive.SizeOfArchive()); })
        .and_then([](std::span<const std::uint8_t> bytes) static { return values::simple_array_of(bytes); });
}

auto localizer_archive(std::optional<const ON_MorphControl&> control) -> std::expected<ON_SimpleArray<std::uint8_t>, values::Rhino_error> {
    if (!control || control->m_localizers.Count() == 0) {
        return ON_SimpleArray<std::uint8_t>{};
    }
    const auto refs = control->m_localizers | std::views::transform([](const ON_Localizer& row) static { return std::cref(row); }) | std::ranges::to<std::vector>();
    return write_localizers(refs);
}

auto decode_localizer(const ON_Localizer& localizer) -> std::optional<rhino_localizer> {
    const double outer = localizer.m_d[0];
    const double support = localizer.m_d[1];
    const double falloff = outer - support;
    if (!ON_IsValid(outer) || !ON_IsValid(support) || support < 0.0 || !ON_IsValidPositiveNumber(falloff)) {
        return std::nullopt;
    }
    switch (localizer.m_type) {
    case ON_Localizer::sphere_type:
        return localizer.m_P.IsValid()
                   ? std::optional{rhino_localizer{
                         .kind = rhino_localizer_kind_sphere, .reserved = 0U, .support_distance = support, .falloff_distance = falloff, .shape = {.center = std::bit_cast<rhino_point>(localizer.m_P)}
                     }}
                   : std::nullopt;
    case ON_Localizer::cylinder_type:
        return localizer.m_P.IsValid() && localizer.m_V.IsValid() && !localizer.m_V.IsTiny()
                   ? std::optional{rhino_localizer{
                         .kind = rhino_localizer_kind_cylinder,
                         .reserved = 0U,
                         .support_distance = support,
                         .falloff_distance = falloff,
                         .shape = {.axis = {.from = std::bit_cast<rhino_point>(localizer.m_P), .to = std::bit_cast<rhino_point>(localizer.m_P + localizer.m_V)}}
                     }}
                   : std::nullopt;
    case ON_Localizer::plane_type: {
        ON_Plane plane;
        return ON_IsValid(localizer.m_P.x) && localizer.m_V.IsValid() && !localizer.m_V.IsTiny()
                   && plane.CreateFromEquation(ON_PlaneEquation{localizer.m_V.x, localizer.m_V.y, localizer.m_V.z, localizer.m_P.x}) && plane.IsValid()
                   ? std::optional{rhino_localizer{
                         .kind = rhino_localizer_kind_plane, .reserved = 0U, .support_distance = support, .falloff_distance = falloff, .shape = {.plane = values::plane_record(plane)}
                     }}
                   : std::nullopt;
    }
    case ON_Localizer::no_type:
    case ON_Localizer::curve_type:
    case ON_Localizer::surface_type:
    case ON_Localizer::distance_type:
    case ON_Localizer::force_32bit_localizer_type:
        return std::nullopt;
    }
}

auto read_localizers(const ON_Geometry& geometry, std::optional<ON_SimpleArray<std::uint8_t>&> retained) -> std::expected<std::vector<rhino_localizer>, values::Rhino_error> {
    const auto control = values::borrowed(ON_MorphControl::Cast(&geometry));
    const auto check = control ? values::require(std::cmp_equal(control->m_varient, std::to_underlying(rhino_control_kind_cage)), values::Rhino_error::mismatched)
                               : values::as<ON_NurbsCage>(geometry).transform([](const ON_NurbsCage&) static noexcept {});
    return check.and_then([&] -> std::expected<std::vector<rhino_localizer>, values::Rhino_error> {
        std::vector<rhino_localizer> decoded;
        std::vector<std::reference_wrapper<const ON_Localizer>> opaque;
        if (control) {
            std::ranges::for_each(control->m_localizers, [&](const ON_Localizer& entry) {
                if (const auto parsed = decode_localizer(entry); parsed) {
                    decoded.push_back(*parsed);
                } else {
                    opaque.push_back(std::cref(entry));
                }
            });
        }
        return values::decode_optional(retained, [&](ON_SimpleArray<std::uint8_t>&) { return write_localizers(opaque); }).transform([&](std::optional<ON_SimpleArray<std::uint8_t>> bytes) {
            if (retained && bytes) {
                *retained = std::move(*bytes);
            }
            return std::move(decoded);
        });
    });
}

auto read_volume(const ON_Geometry& geometry, ON_SimpleArray<double>& points, ON_SimpleArray<double>& knots, std::optional<ON_SimpleArray<std::uint8_t>&> localizers)
    -> std::expected<rhino_cage, values::Rhino_error> {
    const auto control = values::borrowed(ON_MorphControl::Cast(&geometry));
    const auto volume = control ? values::require(std::cmp_equal(control->m_varient, std::to_underlying(rhino_control_kind_cage)), values::Rhino_error::mismatched).transform([&] {
        return std::cref(control->m_nurbs_cage);
    })
                                : values::as<ON_NurbsCage>(geometry);
    return volume.and_then([&](const ON_NurbsCage& cage) {
        const auto transform = control.and_then([](const ON_MorphControl& held) static { return std::optional<const ON_Xform&>{held.m_nurbs_cage0}; });
        return values::require(cage.Dimension() == 3 && cage.IsValid(), values::Rhino_error::invalid)
            .and_then([&] { return values::decode_optional(localizers, [&](ON_SimpleArray<std::uint8_t>&) { return localizer_archive(control); }); })
            .and_then([&](std::optional<ON_SimpleArray<std::uint8_t>> bytes) {
                return read_cage(cage, description_of(cage, transform), points, knots).transform([&](rhino_cage description) {
                    const auto store = [&] { *localizers = std::move(*bytes); };
                    constexpr auto skip = [] static noexcept {};
                    localizers&& bytes ? store() : skip();
                    return description;
                });
            });
    });
}

// --- [CONSTRUCTION]

auto rest_transform(const ON_NurbsCage& cage, const rhino_cage& definition) -> std::expected<ON_Xform, values::Rhino_error> {
    const auto frame = std::bit_cast<ON_Xform>(definition.unit_to_world);
    const auto origin = frame * ON_3dPoint::Origin;
    const std::array dimensions{frame * ON_3dVector::XAxis, frame * ON_3dVector::YAxis, frame * ON_3dVector::ZAxis};
    const std::array domains{cage.Domain(0), cage.Domain(1), cage.Domain(2)};
    const auto active = std::views::indices(axes.size()) | std::views::filter([&dimensions](std::size_t axis) { return !dimensions[axis].IsZero(); }) | std::ranges::to<std::vector>();
    return values::require(!active.empty() && frame.Rank() == 1 + static_cast<int>(active.size()), values::Rhino_error::invalid).and_then([&] {
        auto completed = dimensions;
        if (active.size() == 2U) {
            const std::size_t missing = 3U - active[0] - active[1];
            completed[missing] = ON_CrossProduct(dimensions[active[0]], dimensions[active[1]]);
        } else if (active.size() == 1U) {
            const ON_Plane perpendicular{ON_3dPoint::Origin, dimensions[active[0]]};
            const std::size_t first = (active[0] + 1U) % 3U;
            const std::size_t second = (active[0] + 2U) % 3U;
            completed[first] = perpendicular.xaxis;
            completed[second] = perpendicular.yaxis;
        }
        ON_Xform basis{ON_3dPoint::Origin, completed[0], completed[1], completed[2]};
        const auto span = [&](std::size_t axis) { return dimensions[axis].IsZero() ? 0.0 : domains[axis].Length(); };
        const auto scale = ON_Xform::DiagonalTransformation(span(0), span(1), span(2));
        const auto shift = ON_Xform::TranslationTransformation(domains[0].Min(), domains[1].Min(), domains[2].Min());
        return values::require(basis.Invert(), values::Rhino_error::invalid).and_then([&] {
            return values::check(shift * scale * basis * ON_Xform::TranslationTransformation(ON_3dPoint::Origin - origin));
        });
    });
}

auto build_rest(ON_NurbsCage& cage, const rhino_cage& dimensions) -> std::expected<void, values::Rhino_error> {
    const auto [order0, order1, order2] = std::to_array(dimensions.order);
    const auto [count0, count1, count2] = std::to_array(dimensions.cv_count);
    const auto frame = std::bit_cast<ON_Xform>(dimensions.unit_to_world);
    const ON_BoundingBox unit{ON_3dPoint::Origin, ON_3dPoint{1.0, 1.0, 1.0}};
    return values::require(cage.Create(unit, order0, order1, order2, count0, count1, count2) && (!dimensions.rational || cage.MakeRational()), values::Rhino_error::out_of_memory).and_then([&] {
        return values::require(cage.Transform(frame) && cage.IsValid(), values::Rhino_error::invalid);
    });
}

auto build_cage(ON_NurbsCage& cage, const rhino_cage_definition& definition) -> std::expected<void, values::Rhino_error> {
    return check_dimensions(definition.dimensions).and_then([&](int capacity) {
        return values::build_from(
            [&](std::span<const double> points, std::span<const double> knots) {
                return points.empty() ? values::require(knots.empty(), values::Rhino_error::mismatched).and_then([&] { return build_rest(cage, definition.dimensions); })
                                      : lattice_of(definition.dimensions, capacity, points, knots).and_then([&](const Lattice& lattice) { return write_lattice(cage, lattice); }).and_then([&] {
                                            return values::require(cage.IsValid(), values::Rhino_error::invalid);
                                        });
            },
            values::elements_of(definition.homogeneous_points, definition.coordinate_count),
            values::elements_of(definition.knots, definition.knot_count));
    });
}

auto inherited_localizers(ON_MorphControl& control, std::span<const std::uint8_t> bytes) -> std::expected<void, values::Rhino_error> {
    const auto read = [&] {
        ON_Read3dmBufferArchive archive{bytes.size(), bytes.data(), false, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
        int count{};
        return values::require(archive.ReadInt(&count) && count >= 0 && std::cmp_less_equal(count, bytes.size()) && (count == 0 || control.m_localizers.Reserve(static_cast<std::size_t>(count))),
            values::Rhino_error::invalid)
            .and_then([&] { return values::each(std::views::indices(count), [&](int) { return values::require(control.m_localizers.AppendNew().Read(archive), values::Rhino_error::invalid); }); })
            .and_then([&] { return values::require(archive.AtEnd(), values::Rhino_error::invalid); });
    };
    return bytes.empty() ? std::expected<void, values::Rhino_error>{} : read();
}

// --- [CONTROLS]

auto add_localizer(ON_MorphControl& control, const rhino_localizer& localizer) -> std::expected<void, values::Rhino_error> {
    const auto& [kind, _, support, falloff, shape] = localizer;
    const auto add = [&] {
        return values::visit_enumerator(kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rhino_localizer_kind_control>) -> std::expected<bool, values::Rhino_error> { return control.AddControlLocalizer(support, falloff); },
                [&](magic_enum::enum_constant<rhino_localizer_kind_sphere>) -> std::expected<bool, values::Rhino_error> {
                    return values::point_of(shape.center).transform([&](ON_3dPoint point) { return control.AddSphereLocalizer(point, support, falloff); });
                },
                [&](magic_enum::enum_constant<rhino_localizer_kind_cylinder>) -> std::expected<bool, values::Rhino_error> {
                    return values::line_of(shape.axis).transform([&](ON_Line axis) { return control.AddCylinderLocalizer(axis, support, falloff); });
                },
                [&](magic_enum::enum_constant<rhino_localizer_kind_box>) -> std::expected<bool, values::Rhino_error> {
                    return values::check(std::bit_cast<ON_BoundingBox>(shape.box)).transform([&](ON_BoundingBox box) { return control.AddBoxLocalizer(box, support, falloff); });
                },
                [&](magic_enum::enum_constant<rhino_localizer_kind_plane>) -> std::expected<bool, values::Rhino_error> {
                    return values::plane_of(shape.plane).transform([&](const ON_Plane& plane) { return control.AddPlaneLocalizer(plane, support, falloff); });
                },
                [&](magic_enum::enum_constant<rhino_localizer_kind_convex>) -> std::expected<bool, values::Rhino_error> {
                    return values::elements_of(shape.convex.planes, shape.convex.count)
                        .and_then([](std::span<const rhino_plane> planes) { return values::traverse(planes, values::plane_of); })
                        .and_then([](const std::vector<ON_Plane>& planes) { return values::simple_array_of(planes); })
                        .transform([&](const ON_SimpleArray<ON_Plane>& planes) { return planes.Count() > 0 && control.AddConvexPolygonLocalizer(planes, support, falloff); });
                }
            });
    };
    return values::require(ON_IsValid(support) && support >= 0.0 && ON_IsValidPositiveNumber(falloff) && ON_IsValid(support + falloff), values::Rhino_error::invalid)
        .and_then(add)
        .and_then([](bool accepted) static { return values::require(accepted, values::Rhino_error::invalid); });
}

auto shape_volume(ON_MorphControl& control, const rhino_cage_definition& definition) -> std::expected<void, values::Rhino_error> {
    return build_cage(control.m_nurbs_cage, definition)
        .and_then([&] { return rest_transform(control.m_nurbs_cage, definition.dimensions); })
        .transform([&control](ON_Xform transform) { control.m_nurbs_cage0 = transform; })
        .and_then([&] { return values::elements_of(definition.localizers, definition.localizer_size); })
        .and_then([&](std::span<const std::uint8_t> bytes) { return inherited_localizers(control, bytes); });
}

auto shape_control(ON_MorphControl& control, const rhino_control_definition& definition) -> std::expected<void, values::Rhino_error> {
    const auto& geometry = definition.geometry;
    const auto paired = [&]<typename Geometry>(auto& origin, auto& target, auto set_domain) {
        return values::build_from(
            [&](const Geometry& from, const Geometry& to) {
                return values::require(from.GetNurbForm(origin) != 0 && to.GetNurbForm(target) != 0, values::Rhino_error::invalid).transform(set_domain).and_then([&] {
                    return values::require(control.IsValid(), values::Rhino_error::invalid);
                });
            },
            values::as<Geometry>(geometry.pair.origin),
            values::as<Geometry>(geometry.pair.target));
    };
    return values::visit_enumerator(definition.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_control_kind_cage>) {
                control.m_varient = static_cast<int>(rhino_control_kind_cage);
                return shape_volume(control, geometry.cage);
            },
            [&](magic_enum::enum_constant<rhino_control_kind_curves>) {
                control.m_varient = static_cast<int>(rhino_control_kind_curves);
                return paired.template operator()<ON_Curve>(control.m_nurbs_curve0, control.m_nurbs_curve, [&] { control.m_nurbs_curve_domain = control.m_nurbs_curve0.Domain(); });
            },
            [&](magic_enum::enum_constant<rhino_control_kind_surfaces>) {
                control.m_varient = static_cast<int>(rhino_control_kind_surfaces);
                return paired.template operator()<ON_Surface>(control.m_nurbs_surface0, control.m_nurbs_surface, [&] {
                    std::ranges::transform(std::views::indices(int{std::extent_v<decltype(control.m_nurbs_surface_domain)>}), std::ranges::begin(control.m_nurbs_surface_domain), [&](int axis) {
                        return control.m_nurbs_surface0.Domain(axis);
                    });
                });
            }
        });
}

auto create_control(const rhino_control_definition& definition, std::span<const rhino_localizer> localizers) -> std::expected<std::unique_ptr<ON_MorphControl>, values::Rhino_error> {
    auto made = std::make_unique<ON_MorphControl>();
    return shape_control(*made, definition).and_then([&] { return values::each(localizers, [&](const rhino_localizer& row) { return add_localizer(*made, row); }); }).transform([&] {
        return std::move(made);
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [CAGES]

extern "C" rhino_status rhino_cage_read(const void* geometry, rhino_cage* cage, void* homogeneous_points, void* knots, void* _Nullable localizers) noexcept {
    return values::boundary(
        values::borrowed(cage),
        [=](ON_SimpleArray<double>& points, ON_SimpleArray<double>& parameters) {
            const auto archive = values::borrowed(static_cast<ON_SimpleArray<std::uint8_t>*>(localizers));
            return values::as<ON_Geometry>(geometry).and_then([&](const ON_Geometry& lent) { return read_volume(lent, points, parameters, archive); });
        },
        values::borrowed(static_cast<ON_SimpleArray<double>*>(homogeneous_points)),
        values::borrowed(static_cast<ON_SimpleArray<double>*>(knots)));
}

extern "C" rhino_status rhino_cage_localizers_read(const void* geometry, rhino_rows localizers, void* _Nullable retained) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            const auto archive = values::borrowed(static_cast<ON_SimpleArray<std::uint8_t>*>(retained));
            return values::as<ON_Geometry>(geometry)
                .and_then([&](const ON_Geometry& lent) { return read_localizers(lent, archive); })
                .transform([&receiver](const std::vector<rhino_localizer>& decoded) { values::deliver(receiver, decoded); });
        },
        values::receiver_of(localizers));
}

extern "C" rhino_status rhino_cage_refine(
    const rhino_cage_definition* definition, int32_t direction, double knot, int32_t multiplicity, rhino_cage* cage, void* homogeneous_points, void* knots) noexcept {
    return values::boundary(
        values::borrowed(cage),
        [knot, direction, multiplicity](const rhino_cage_definition& data, ON_SimpleArray<double>& points, ON_SimpleArray<double>& parameters) {
            ON_SimpleArray<double> rest_points;
            ON_SimpleArray<double> rest_knots;
            const auto rest = [&](int capacity) {
                ON_NurbsCage made;
                return build_rest(made, data.dimensions).and_then([&] { return read_cage(made, data.dimensions, rest_points, rest_knots); }).and_then([&](const rhino_cage& dimensions) {
                    return lattice_of(dimensions, capacity, rest_points, rest_knots);
                });
            };
            return values::require(direction >= 0 && std::cmp_less(direction, axes.size()) && ON_IsValid(knot), values::Rhino_error::out_of_range)
                .and_then([&] { return check_dimensions(data.dimensions); })
                .and_then([&](int capacity) {
                    return values::build_from(
                        [&](std::span<const double> given, std::span<const double> spaced) {
                            return given.empty() ? values::require(spaced.empty(), values::Rhino_error::mismatched).and_then([&] { return rest(capacity); })
                                                 : lattice_of(data.dimensions, capacity, given, spaced);
                        },
                        values::elements_of(data.homogeneous_points, data.coordinate_count),
                        values::elements_of(data.knots, data.knot_count));
                })
                .and_then([&](const Lattice& lattice) { return refine(lattice, static_cast<std::size_t>(direction), knot, multiplicity, points, parameters); });
        },
        values::borrowed(definition),
        values::borrowed(static_cast<ON_SimpleArray<double>*>(homogeneous_points)),
        values::borrowed(static_cast<ON_SimpleArray<double>*>(knots)));
}

extern "C" rhino_status rhino_cage_section_create(const rhino_cage_definition* definition, int32_t direction, double parameter, void* _Nullable* _Nonnull surface) noexcept {
    return values::boundary(
        values::borrowed(surface),
        [=](const rhino_cage_definition& data) {
            ON_NurbsCage cage;
            return values::require(direction >= 0 && std::cmp_less(direction, axes.size()) && ON_IsValid(parameter), values::Rhino_error::out_of_range)
                .and_then([&] { return build_cage(cage, data); })
                .and_then([&] { return values::require(cage.Domain(direction).Includes(parameter), values::Rhino_error::out_of_range); })
                .and_then([&] { return values::adopt(std::unique_ptr<ON_Geometry>{cage.IsoSurface(direction, parameter)}); });
        },
        values::borrowed(definition));
}

// --- [CONTROLS]

extern "C" rhino_status rhino_morph_control_create(const rhino_control_definition* definition, const rhino_localizer* _Nullable localizers, size_t count, void* _Nullable* _Nonnull control) noexcept {
    return values::boundary(
        values::borrowed(control),
        [=](const rhino_control_definition& data) { return values::elements_of(localizers, count).and_then([&](std::span<const rhino_localizer> rows) { return create_control(data, rows); }); },
        values::borrowed(definition));
}

}
