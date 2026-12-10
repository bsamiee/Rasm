#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>
#include <opennurbs.h>
#include <opennurbs_arc.h>
#include <opennurbs_arccurve.h>
#include <opennurbs_bounding_box.h>
#include <opennurbs_hatch.h>
#include <opennurbs_linecurve.h>
#include <opennurbs_plane.h>
#include <opennurbs_point.h>
#include <opennurbs_sha1.h>
#include <opennurbs_viewport.h>
#include <opennurbs_xform.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <mdspan>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/pmu_counters.hpp"
#include "bench/runner.hpp"

namespace {

using rasm::bench::Deterministic_lcg;
using rasm::bench::digest_floats;
using rasm::bench::digest_seed;
using rasm::bench::mix_u64;
using rasm::bench::Pmu_scope;
using rasm::bench::verify_oracle;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t sdk_pipeline_seed = 0x5D60'2026U;
constexpr std::size_t pick_pointer_count = 256U;

// --- [MODELS] --------------------------------------------------------------------------

struct Primitive_spec {
    ON_Plane plane{ON_Plane::World_xy};
    double inner_radius{1.0};
    double outer_radius{2.5};
    double start_angle{0.0};
    double end_angle{ON_PI};
    std::uint32_t kind{0U};
    std::uint32_t reserved{0U};
};

struct Pick_part {
    ON_BoundingBox local_box{};
    ON_Xform world_xform{ON_Xform::IdentityTransformation};
    ON_3dPoint origin{};
    double pick_radius{14.0};
    std::uint32_t part_id{0U};
    std::uint32_t reserved{0U};
};

struct Pick_hit {
    double distance{std::numeric_limits<double>::infinity()};
    double depth{std::numeric_limits<double>::infinity()};
    std::uint32_t part_id{0U};
    std::uint32_t reserved{0U};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto make_viewport(bool perspective) -> ON_Viewport {
    ON_Viewport vp;
    const bool proj_ok = vp.SetProjection(perspective ? ON::perspective_view : ON::parallel_view);
    const bool cam_ok = vp.SetCameraLocation(ON_3dPoint{45.0, -55.0, 38.0});
    const bool dir_ok = vp.SetCameraDirection(ON_3dVector{-45.0, 55.0, -38.0});
    const bool up_ok = vp.SetCameraUp(ON_3dVector::ZAxis);
    const bool frust_ok = perspective ? vp.SetFrustum(-1.6, 1.6, -0.9, 0.9, 1.0, 400.0) : vp.SetFrustum(-80.0, 80.0, -45.0, 45.0, 1.0, 400.0);
    const bool port_ok = vp.SetScreenPort(0, 1920, 1080, 0, 0, 1);
    bool configured = proj_ok && cam_ok && dir_ok && up_ok && frust_ok && port_ok;
    benchmark::DoNotOptimize(configured);
    return vp;
}

auto accumulate_primitive(ON_SHA1& sha1, const Primitive_spec& spec) -> std::uint64_t {
    if (spec.kind == 0U) {
        const ON_Arc arc{ON_Circle{spec.plane, spec.outer_radius}, ON_Interval{spec.start_angle, spec.end_angle}};
        const ON_ArcCurve curve{arc};
        const ON_3dPoint mid = curve.PointAt(arc.Domain().Mid());
        sha1.AccumulateDouble(mid.x);
        sha1.AccumulateDouble(mid.y);
        return static_cast<std::uint64_t>(curve.IsValid());
    }
    if (spec.kind == 1U) {
        const ON_3dPoint start = spec.plane.PointAt(spec.inner_radius, 0.0);
        const ON_3dPoint end = spec.plane.PointAt(spec.outer_radius * std::cos(spec.end_angle), spec.outer_radius * std::sin(spec.end_angle));
        const ON_LineCurve line{start, end};
        double length = 0.0;
        if (line.GetLength(&length)) {
            sha1.AccumulateDouble(length);
        }
        return static_cast<std::uint64_t>(line.IsValid());
    }
    auto outer = std::make_unique<ON_ArcCurve>(ON_Circle{spec.plane, spec.outer_radius});
    const ON_Xform local = ON_Xform::RotationTransformation(spec.plane, ON_xy_plane);
    if (!outer->Transform(local) || !outer->ChangeDimension(2)) {
        return 0U;
    }
    ON_Hatch hatch;
    hatch.SetPlane(spec.plane);
    auto loop = std::make_unique<ON_HatchLoop>(outer.release(), ON_HatchLoop::ltOuter);
    hatch.AddLoop(loop.release());
    if (hatch.LoopCount() <= 0) {
        return 0U;
    }
    sha1.AccumulateInteger32(hatch.LoopCount());
    return 1U;
}

auto build_primitive_batch(std::span<const Primitive_spec> specs) -> std::uint64_t {
    ON_SHA1 sha1;
    const std::uint64_t built_count = std::ranges::fold_left(specs, std::uint64_t{0U}, [&sha1](std::uint64_t acc, const Primitive_spec& spec) { return acc + accumulate_primitive(sha1, spec); });
    const ON_SHA1_Hash hash = sha1.Hash();
    const auto words = std::bit_cast<std::array<std::uint32_t, 5>>(hash.m_digest);
    return mix_u64(mix_u64(built_count, words[0]), (std::uint64_t{words[1]} << 32U) | std::uint64_t{words[2]});
}

auto primitive_builds_bench(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Deterministic_lcg lcg{sdk_pipeline_seed ^ 0x9210'0000U ^ static_cast<std::uint32_t>(count)};
    const std::vector<Primitive_spec> specs = std::views::indices(count)
                                              | std::views::transform([&lcg](std::size_t index) {
                                                    const ON_3dPoint origin{lcg.next_signed_unit() * 40.0, lcg.next_signed_unit() * 40.0, lcg.next_signed_unit() * 20.0};
                                                    const double angle = lcg.next_unit() * ON_2PI;
                                                    const ON_3dVector xaxis{std::cos(angle), std::sin(angle), 0.0};
                                                    const ON_3dVector yaxis{-std::sin(angle), std::cos(angle), 0.0};
                                                    return Primitive_spec{
                                                        .plane = ON_Plane{origin, xaxis, yaxis},
                                                        .inner_radius = 0.5 + (lcg.next_unit() * 1.5),
                                                        .outer_radius = 2.5 + (lcg.next_unit() * 4.0),
                                                        .start_angle = 0.0,
                                                        .end_angle = 0.5 + (lcg.next_unit() * (ON_2PI - 0.6)),
                                                        .kind = static_cast<std::uint32_t>(index % 3U),
                                                    };
                                                })
                                              | std::ranges::to<std::vector>();
    const std::uint64_t expected_digest = build_primitive_batch(specs);
    std::uint64_t last_digest = 0U;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::uint64_t digest = build_primitive_batch(specs);
            benchmark::DoNotOptimize(digest);
            benchmark::ClobberMemory();
            last_digest = digest;
        }
    }
    verify_oracle(state, expected_digest != 0U && last_digest == expected_digest, "RhinoSdk primitive builds oracle mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count));
    state.SetComplexityN(state.range(0));
}

auto pick_closest_part(std::span<const Pick_part> parts, const ON_Xform& world_to_screen, const ON_Xform& world_to_camera, ON_2dPoint pointer) noexcept -> std::optional<Pick_hit> {
    return std::ranges::fold_left(parts, std::optional<Pick_hit>{}, [&](std::optional<Pick_hit> best, const Pick_part& part) noexcept {
        ON_BoundingBox screen_box = part.local_box;
        if (!screen_box.Transform(world_to_screen * part.world_xform) || !screen_box.IsValid()) {
            return best;
        }
        const ON_BoundingBox flat{ON_3dPoint{screen_box.m_min.x, screen_box.m_min.y, 0.0}, ON_3dPoint{screen_box.m_max.x, screen_box.m_max.y, 0.0}};
        const double distance = flat.MinimumDistanceTo(ON_3dPoint{pointer.x, pointer.y, 0.0});
        if (distance > part.pick_radius) {
            return best;
        }
        const double depth = -(world_to_camera * part.origin).z;
        const Pick_hit candidate{.distance = distance, .depth = depth, .part_id = part.part_id};
        return !best || candidate.distance < best->distance || (!(best->distance < candidate.distance) && candidate.depth < best->depth) ? std::optional{candidate} : best;
    });
}

auto hit_testing_bench(benchmark::State& state, bool perspective) -> void {
    const auto part_count = static_cast<std::size_t>(state.range(0));
    Deterministic_lcg lcg{sdk_pipeline_seed ^ (perspective ? 0x4170'0001U : 0x4170'0002U) ^ static_cast<std::uint32_t>(part_count)};
    const ON_Viewport vp = make_viewport(perspective);
    ON_Xform world_to_screen;
    ON_Xform world_to_camera;
    const bool xforms_ok = vp.GetXform(ON::world_cs, ON::screen_cs, world_to_screen) && vp.GetXform(ON::world_cs, ON::camera_cs, world_to_camera);
    verify_oracle(state, xforms_ok, "ON_Viewport transforms unavailable");
    const std::vector<Pick_part> parts = std::views::indices(part_count)
                                         | std::views::transform([&lcg](std::size_t index) {
                                               const ON_3dPoint origin{lcg.next_signed_unit() * 35.0, lcg.next_signed_unit() * 35.0, lcg.next_signed_unit() * 18.0};
                                               const double half = 0.6 + (lcg.next_unit() * 1.4);
                                               return Pick_part{
                                                   .local_box = ON_BoundingBox{ON_3dPoint{-half, -half, -half}, ON_3dPoint{half, half, half}},
                                                   .world_xform = ON_Xform::TranslationTransformation(origin - ON_3dPoint::Origin),
                                                   .origin = origin,
                                                   .pick_radius = 16.0,
                                                   .part_id = static_cast<std::uint32_t>(index),
                                               };
                                           })
                                         | std::ranges::to<std::vector>();
    const std::vector<ON_2dPoint> pointers = std::views::indices(pick_pointer_count)
                                             | std::views::transform([&parts, &world_to_screen, &lcg](std::size_t index) {
                                                   const ON_3dPoint projected = world_to_screen * parts[index % parts.size()].origin;
                                                   return ON_2dPoint{projected.x + (lcg.next_signed_unit() * 6.0), projected.y + (lcg.next_signed_unit() * 6.0)};
                                               })
                                             | std::ranges::to<std::vector>();
    const auto run_picks = [&] noexcept {
        return std::ranges::fold_left(pointers, digest_seed, [&](std::uint64_t acc, ON_2dPoint pointer) noexcept {
            const std::optional<Pick_hit> hit = pick_closest_part(parts, world_to_screen, world_to_camera, pointer);
            return hit ? mix_u64(acc, hit->part_id + 1U) : mix_u64(acc, 0U);
        });
    };
    const std::uint64_t expected_digest = run_picks();
    std::uint64_t last_digest = 0U;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::uint64_t digest = run_picks();
            benchmark::DoNotOptimize(digest);
            benchmark::ClobberMemory();
            last_digest = digest;
        }
    }
    verify_oracle(state, expected_digest != digest_seed && last_digest == expected_digest, "RhinoSdk hit-testing oracle mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(part_count * pick_pointer_count));
    state.SetComplexityN(state.range(0));
}

auto hit_testing_perspective(benchmark::State& state) -> void { hit_testing_bench(state, true); }

auto hit_testing_ortho(benchmark::State& state) -> void { hit_testing_bench(state, false); }

auto flip_depth_rows(std::span<float> pixels, std::size_t width, std::size_t height) noexcept [[clang::nonallocating]] -> void {
    const std::mdspan<float, std::dextents<std::size_t, 2>> grid{pixels.data(), height, width};
    for (const std::size_t row : std::views::indices(height / 2U)) {
        for (const std::size_t col : std::views::indices(width)) {
            std::swap(grid[row, col], grid[height - 1U - row, col]);
        }
    }
}

auto frames_projection_and_depth_flip(benchmark::State& state) -> void {
    const auto width = static_cast<std::size_t>(state.range(0));
    const auto height = static_cast<std::size_t>(state.range(1));
    const std::size_t pixel_count = width * height;
    ON_Viewport vp = make_viewport(true);
    const bool port_ok = vp.SetScreenPort(0, static_cast<int>(width), static_cast<int>(height), 0, 0, 1);
    verify_oracle(state, port_ok, "Failed to configure viewport screen port");
    Deterministic_lcg lcg{sdk_pipeline_seed ^ 0xF2A0'0000U ^ static_cast<std::uint32_t>(width)};
    std::vector<float> depth = std::views::indices(pixel_count) | std::views::transform([&lcg](std::size_t) noexcept { return static_cast<float>(lcg.next_unit()); }) | std::ranges::to<std::vector>();
    const std::uint64_t original_digest = digest_floats(depth);
    const auto hash_projection = [&vp] -> std::uint64_t {
        ON_Xform camera;
        ON_Xform device;
        ON_Xform local;
        const bool ok = vp.GetXform(ON::world_cs, ON::camera_cs, camera) && vp.GetXform(ON::world_cs, ON::screen_cs, device) && vp.GetXform(ON::screen_cs, ON::world_cs, local);
        if (!ok) {
            return 0U;
        }
        ON_SHA1 sha1;
        sha1.AccumulateSubHash(vp.ViewProjectionContentHash());
        const ON_Xform inv_camera = camera.Inverse();
        std::ranges::for_each(inv_camera.m_xform | std::views::join, [&sha1](double entry) { sha1.AccumulateDouble(entry); });
        const ON_SHA1_Hash hash = sha1.Hash();
        const auto words = std::bit_cast<std::array<std::uint32_t, 5>>(hash.m_digest);
        return mix_u64(words[0], (std::uint64_t{words[1]} << 32U) | std::uint64_t{words[2]});
    };
    const std::uint64_t expected_proj_hash = hash_projection();
    std::uint64_t last_proj_hash = 0U;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::uint64_t proj = hash_projection();
            flip_depth_rows(depth, width, height);
            flip_depth_rows(depth, width, height);
            benchmark::DoNotOptimize(proj);
            benchmark::ClobberMemory();
            last_proj_hash = proj;
        }
    }
    const std::uint64_t final_digest = digest_floats(depth);
    verify_oracle(state, expected_proj_hash != 0U && last_proj_hash == expected_proj_hash && final_digest == original_digest, "RhinoSdk frames projection/depth flip oracle mismatch");
    state.SetBytesProcessed(state.iterations() * static_cast<std::int64_t>(pixel_count * sizeof(float) * 2U));
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(pixel_count));
    state.SetComplexityN(static_cast<benchmark::ComplexityN>(pixel_count));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array<const benchmark::Benchmark*, 4>{
            benchmark::RegisterBenchmark("RhinoSdk/PrimitiveBuilds", primitive_builds_bench)->Arg(1000)->Arg(10000)->Unit(benchmark::kMillisecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("RhinoSdk/HitTestingPerspective", hit_testing_perspective)->Arg(200)->Arg(2000)->Unit(benchmark::kMillisecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("RhinoSdk/HitTestingOrtho", hit_testing_ortho)->Arg(200)->Arg(2000)->Unit(benchmark::kMillisecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("RhinoSdk/FramesProjectionAndDepthFlip", frames_projection_and_depth_flip)
                ->Args({512, 512})
                ->Args({1920, 1080})
                ->Unit(benchmark::kMicrosecond)
                ->Complexity(benchmark::oN),
        };
    });
}
