#include "rhino/modeling/morphs.h"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/core/runtime.h"

namespace rasm::bench::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double half_extent = 10.0;
constexpr int lattice_side = 4;

// --- [MODELS] --------------------------------------------------------------------------

struct Morph_fixture {
    ON_LineCurve origin{ON_3dPoint{-half_extent, 0.0, 0.0}, ON_3dPoint{half_extent, 0.0, 0.0}};
    ON_ArcCurve target{ON_Arc{ON_Plane::World_xy, ON_3dPoint::Origin, half_extent, ON_PI}};
    std::vector<rasm_rhino_point> lattice;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lattice_of(Deterministic_lcg& lcg) -> std::vector<rasm_rhino_point> {
    const auto at = [](std::size_t step) { return -half_extent + (2.0 * half_extent * static_cast<double>(step) / static_cast<double>(lattice_side - 1)); };
    return std::views::indices(std::size_t{lattice_side} * lattice_side * lattice_side) | std::views::transform([&](std::size_t index) {
        const auto [dx, dy, dz] = lcg.next_perturbation(1.0);
        return rasm_rhino_point{.x = at(index % lattice_side) + dx, .y = at((index / lattice_side) % lattice_side) + dy, .z = at(index / lattice_side / lattice_side) + dz};
    }) | std::ranges::to<std::vector>();
}

auto definition_of(Morph kind, const Morph_fixture& fixture) -> rasm_rhino_morph_definition {
    const auto world_to_unit = ON_Xform::TranslationTransformation(0.5, 0.5, 0.5) * ON_Xform::DiagonalTransformation(0.5 / half_extent);
    return std::array{
        rasm_rhino_morph_definition{
            .kind = rasm_rhino_morph_kind_bend,
            .reserved = 0U,
            .source =
                {
                    .bend =
                        {
                            .spine = {.from = {.x = -half_extent, .y = 0.0, .z = 0.0}, .to = {.x = half_extent, .y = 0.0, .z = 0.0}},
                            .through = {.x = half_extent, .y = 0.4 * half_extent, .z = 0.0},
                            .angle_degrees = 90.0,
                            .straight = false,
                            .symmetric = false,
                            .non_attenuated = false,
                            .reserved = {},
                        },
                },
        },
        rasm_rhino_morph_definition{
            .kind = rasm_rhino_morph_kind_flow,
            .reserved = 0U,
            .source =
                {
                    .flow =
                        {
                            .origin = static_cast<const ON_Geometry*>(&fixture.origin),
                            .target = static_cast<const ON_Geometry*>(&fixture.target),
                            .surface = nullptr,
                            .radii = {.t0 = ON_UNSET_VALUE, .t1 = ON_UNSET_VALUE},
                            .reverse_origin = false,
                            .reverse_target = false,
                            .prevent_stretching = false,
                            .stairlike = false,
                            .reserved = 0U,
                        },
                },
        },
        rasm_rhino_morph_definition{
            .kind = rasm_rhino_morph_kind_lattice,
            .reserved = 0U,
            .source =
                {
                    .lattice =
                        {
                            .world_to_unit = std::bit_cast<rasm_rhino_xform>(world_to_unit),
                            .cv_count = {lattice_side, lattice_side, lattice_side},
                            .count = static_cast<std::uint32_t>(fixture.lattice.size()),
                            .points = fixture.lattice.data(),
                        },
                },
        },
    }[std::to_underlying(kind)];
}

auto points_of(std::size_t count, Deterministic_lcg& lcg) -> std::vector<rasm_rhino_point> {
    return std::views::indices(count) | std::views::transform([&lcg](std::size_t) {
        return rasm_rhino_point{.x = lcg.next_signed_unit() * half_extent, .y = lcg.next_signed_unit() * half_extent * 0.25, .z = lcg.next_signed_unit() * half_extent * 0.25};
    }) | std::ranges::to<std::vector>();
}

auto digest_of(std::ranges::input_range auto&& points) -> std::uint64_t {
    return std::ranges::fold_left(points, digest_seed, [](std::uint64_t digest, const rasm_rhino_point& point) { return mix_f64(mix_f64(mix_f64(digest, point.x), point.y), point.z); });
}

auto expected_digest_of(const ON_SpaceMorph& morph, const std::vector<rasm_rhino_point>& points) -> std::uint64_t {
    return digest_of(points | std::views::transform([&morph](const rasm_rhino_point& point) { return std::bit_cast<rasm_rhino_point>(morph.MorphPoint(std::bit_cast<ON_3dPoint>(point))); }));
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto points_morph(benchmark::State& state, Morph kind) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Deterministic_lcg lcg{modeling_seed ^ static_cast<std::uint32_t>(count)};
    const Morph_fixture fixture{.lattice = lattice_of(lcg)};
    const rasm_rhino_morph_definition definition = definition_of(kind, fixture);
    std::unique_ptr<void, decltype(&rasm_rhino_morph_destroy)> morph{nullptr, rasm_rhino_morph_destroy};
    const bool created = rasm_rhino_morph_create(&definition, std::out_ptr(morph)) == rasm_rhino_status_done;
    const auto points = points_of(count, lcg);
    const std::uint64_t expected_digest = created ? expected_digest_of(*static_cast<const ON_SpaceMorph*>(morph.get()), points) : digest_seed;
    std::vector<rasm_rhino_point> morphed(count);
    verify_oracle(state, created, "rasm_rhino_morph_create refused the morph fixture");
    const auto last = measure(state, [&] { return rasm_rhino_points_morph(morph.get(), points.data(), points.size(), morphed.data()); });
    verify_oracle(state, last == rasm_rhino_status_done && digest_of(morphed) == expected_digest, "rasm_rhino_points_morph differs from ON_SpaceMorph::MorphPoint");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count));
    state.SetComplexityN(state.range(0));
}

}
