#include "rhino/interactive/hosts.h"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <ranges>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "display_lists.hpp"
#include "rhino/interactive/gumball.h"
#include "rhino/interactive/input.h"

namespace rasm::bench::interactive {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto host_cycle(benchmark::State& state, rasm_rhino_host_kind kind) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto fixture = display_list_of(count, list_components, lcg, chained, marker_of);
    with_curves(state, count, [&](auto&, auto serial, const auto&, const auto& ids) {
        const rasm_rhino_look_effect tint{.data = {.tint = {}}, .kind = rasm_rhino_look_kind_tinted, .reserved = 0U};
        const rasm_rhino_object_look look{.scope = {.objects = ids.data(), .count = ids.size(), .geometry = 0U, .selection = rasm_rhino_selection_scope_any}, .effects = &tint, .effect_count = 1U};
        const std::array hosts{rasm_rhino_host_data{.overlay = {.viewport = {}, .owner = {}, .document = CRhinoDoc::NullRuntimeSerialNumber}},
            rasm_rhino_host_data{.widget = {.associated = ids.data(), .attributes = nullptr, .associated_count = ids.size(), .document = serial, .follows = true, .reserved = {}}},
            rasm_rhino_host_data{.phantom = serial},
            rasm_rhino_host_data{.grips = {.document = serial, .id = ids.front()}},
            rasm_rhino_host_data{.conduit = {.viewports = nullptr,
                                     .looks = &look,
                                     .clipping = nullptr,
                                     .depth = nullptr,
                                     .lights = nullptr,
                                     .viewport_count = 0U,
                                     .look_count = 1U,
                                     .clipping_count = 0U,
                                     .document = serial,
                                     .lighting = 0,
                                     .space = ON::model_space,
                                     .flags = rasm_rhino_conduit_flags_extents}}};
        const rasm_rhino_host spec{.data = hosts[std::to_underlying(kind)], .kind = kind, .reserved = 0U};
        with_list(state, fixture, [&](auto* session, auto list) {
            const auto last = measure(state, [&] {
                rasm_rhino_handle host{};
                return rasm_rhino_host_add(session, list, &spec, &host) == rasm_rhino_status_done && bounds_of(session, list).IsValid() && rasm_rhino_release(session, host) == rasm_rhino_status_done;
            });
            verify_oracle(state, last, "Rhino refused to bind, resolve or release a display host");
            processed(state, count, static_cast<std::int64_t>(count * sizeof(rasm_rhino_part)));
        });
    });
}

[[gnu::aligned(128)]] auto gumball(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    with_curves(state, count, [&](auto&, auto serial, const auto&, const auto& ids) {
        rasm_rhino_gumball_frame frame{};
        const auto status = measure(state, [&] { return rasm_rhino_gumball_frame_read(serial, ids.data(), ids.size(), nullptr, &frame); });
        verify_oracle(state, status == rasm_rhino_status_done && frame.plane.origin.x > 0.0 && frame.plane.origin.y > 0.0, "selection did not produce a gumball frame");
        processed(state, count, static_cast<std::int64_t>(count * sizeof(rasm_rhino_uuid)));
    });
}

[[gnu::aligned(128)]] auto guide(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto guides = std::views::indices(count) | std::views::transform([&](auto index) {
        return rasm_rhino_point_guide{.geometry = nullptr,
            .constraint = {},
            .base_object = {},
            .excluded = {},
            .draw_bounds = {},
            .base = {.x = index * 0.25, .y = lcg.next_signed_unit(), .z = lcg.next_signed_unit()},
            .distance = 2.0 + lcg.next_unit(),
            .flags = rasm_rhino_drag_flags_none,
            .elevator = 0,
            .has_base = true,
            .has_distance = true,
            .reserved = {}};
    }) | std::ranges::to<std::vector>();
    CRhinoGetPoint getter;
    const auto accepted = measure(state, [&] { return std::ranges::all_of(guides, [&](const auto& spec) { return rasm_rhino_input_point_guide(&getter, &spec) == rasm_rhino_status_done; }); });
    verify_oracle(state, accepted, "point constraints were refused");
    processed(state, count, static_cast<std::int64_t>(count * sizeof(rasm_rhino_point_guide)));
}

}
