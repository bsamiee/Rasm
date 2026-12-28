#include "rhino/modeling/morphs.h"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <random>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "data/outcomes/traversal.hpp"
#include "morphs.hpp"
#include "rhino/arguments.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/modeling/cages.h"

namespace bench::modeling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t deformation_seed = 0x517CC1B7U;
constexpr double half_extent = 10.0;
constexpr int cage_order = 4;

// --- [TYPES] ---------------------------------------------------------------------------

struct Caged_morph {
    ON_NurbsCage cage;
    ON_Xform world_to_parameter;
    std::unique_ptr<rhino_morph, std::constant_wrapper<rhino_morph_destroy>> morph;

    auto places(const ON_3dPoint& source, const ON_3dPoint& moved) const -> bool { return cage.PointAt(world_to_parameter * source).DistanceTo(moved) <= ON_SQRT_EPSILON * half_extent; }
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto caged_morph(std::mt19937& engine) -> std::expected<Caged_morph, std::string> {
    ON_MorphControl control;
    auto& cage = control.m_nurbs_cage;
    control.m_varient = static_cast<int>(rhino_control_kind_cage);
    cage = ON_NurbsCage{
        ON_BoundingBox{ON_3dPoint{-half_extent, -half_extent, -half_extent}, ON_3dPoint{half_extent, half_extent, half_extent}}, cage_order, cage_order, cage_order, cage_order, cage_order, cage_order
    };
    return rhino::values::require(ON_GetCageXform(cage, control.m_nurbs_cage0), rhino::values::Rhino_error::invalid)
        .and_then([&] {
            return data::outcomes::each(std::views::indices(cage.CVCount()), [&](int index) {
                const auto [r, s, t] = std::array{index % cage_order, index / cage_order % cage_order, index / cage_order / cage_order};
                ON_3dPoint point;
                const bool held = cage.GetCV(r, s, t, point);
                const auto jitter = [&engine] { return std::uniform_real_distribution<>{-1.0, 1.0}(engine); };
                return rhino::values::require(held && cage.SetCV(r, s, t, point + ON_3dVector{jitter(), jitter(), jitter()}), rhino::values::Rhino_error::invalid);
            });
        })
        .and_then([&] {
            const rhino_morph_definition definition{.kind = rhino_morph_kind_control, .reserved = 0U, .source = {.control = &control}};
            Caged_morph made{.cage = cage, .world_to_parameter = control.m_nurbs_cage0, .morph = nullptr};
            return rhino::values::outcome_of(rhino_morph_create(&definition, 1U, std::out_ptr(made.morph))).transform([&made] { return std::move(made); });
        })
        .transform_error([](rhino::values::Rhino_error) static { return std::string{"Rhino refused the cage fixture"}; });
}

auto sampled_point(std::mt19937& engine) -> ON_3dPoint {
    const auto along = [&engine](double reach) { return std::uniform_real_distribution<>{-reach, reach}(engine); };
    return ON_3dPoint{along(half_extent), along(0.25 * half_extent), along(0.25 * half_extent)};
}

auto measured(benchmark::State& state, std::invocable auto apply, std::invocable auto refill) -> std::expected<void, std::string> {
    const auto status = measure(state, apply, refill);
    verify(state, rhino_status_done, status);
    return state.skipped() ? std::unexpected{std::string{"Rhino refused the measured morph"}} : std::expected<void, std::string>{};
}

}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto morph_points(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    std::mt19937 engine{deformation_seed ^ static_cast<std::uint32_t>(count)};
    const auto matched = caged_morph(engine).and_then([&](const Caged_morph& caged) {
        std::vector<rhino_point> points(count);
        std::ranges::generate(points, [&engine] { return std::bit_cast<rhino_point>(sampled_point(engine)); });
        auto moved = points;
        return measured(
            state, [&] { return rhino_morph_points_apply(caged.morph.get(), moved.data(), moved.size()); }, [&] { std::ranges::copy(points, moved.begin()); })
            .transform([&] {
                return std::ranges::count_if(std::views::zip(points, moved), [&caged](const auto& pair) {
                    const auto& [source, placed] = pair;
                    return caged.places(std::bit_cast<ON_3dPoint>(source), std::bit_cast<ON_3dPoint>(placed));
                });
            });
    });
    verify(state, static_cast<std::ptrdiff_t>(count), matched);
    processed(state, state.range(0), 2U * count * sizeof(rhino_point));
}

[[gnu::aligned(128)]] auto morph_mesh(benchmark::State& state) -> void {
    const auto side = static_cast<int>(state.range(0));
    const int count = side * side;
    std::mt19937 engine{deformation_seed ^ static_cast<std::uint32_t>(count)};
    const auto matched = caged_morph(engine).and_then([&](const Caged_morph& caged) {
        ON_Mesh flat{(side - 1) * (side - 1), count, true, true};
        std::ranges::for_each(std::views::indices(count), [&](int index) { flat.SetVertex(index, sampled_point(engine)); });
        std::ranges::for_each(std::views::indices((side - 1) * (side - 1)), [&](int face) {
            const int first = face / (side - 1) * side + face % (side - 1);
            flat.SetQuad(face, first, first + 1, first + side + 1, first + side);
        });
        flat.ComputeVertexNormals();
        ON_Mesh moved{flat};
        constexpr rhino_morph_settings settings{.tolerance = 0.001, .preserve_structure = false, .quick_preview = false, .reserved = {}};
        return measured(
            state, [&] { return rhino_morph_geometry_apply(caged.morph.get(), settings, &moved); }, [&] { moved = flat; })
            .transform([&] { return std::ranges::count_if(std::views::indices(count), [&](int index) { return caged.places(flat.Vertex(index), moved.Vertex(index)); }); });
    });
    verify(state, static_cast<std::ptrdiff_t>(count), matched);
    processed(state, count, static_cast<std::size_t>(count) * (sizeof(ON_3dPoint) + sizeof(ON_3fPoint) + sizeof(ON_3fVector)));
}

}
