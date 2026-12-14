#pragma once

#include <array>
#include <functional>
#include <optional>
#include <span>

#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::scene {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr Correspondence point_styles{
    Row{.encoded = rasm_rhino_point_style{0}, .decoded = RPS_SQUARE},
    Row{.encoded = rasm_rhino_point_style{1}, .decoded = RPS_CONTROL_POINT},
    Row{.encoded = rasm_rhino_point_style{2}, .decoded = RPS_ACTIVE_POINT},
    Row{.encoded = rasm_rhino_point_style{3}, .decoded = RPS_X},
    Row{.encoded = rasm_rhino_point_style{4}, .decoded = RPS_CIRCLE},
    Row{.encoded = rasm_rhino_point_style{5}, .decoded = RPS_ROUND_CONTROL_POINT},
    Row{.encoded = rasm_rhino_point_style{6}, .decoded = RPS_ROUND_ACTIVE_POINT},
    Row{.encoded = rasm_rhino_point_style{7}, .decoded = RPS_TRIANGLE},
    Row{.encoded = rasm_rhino_point_style{8}, .decoded = RPS_HEART},
    Row{.encoded = rasm_rhino_point_style{9}, .decoded = RPS_CHEVRON},
    Row{.encoded = rasm_rhino_point_style{10}, .decoded = RPS_CLOVER},
    Row{.encoded = rasm_rhino_point_style{11}, .decoded = RPS_TAG},
    Row{.encoded = rasm_rhino_point_style{12}, .decoded = RPS_ASTERISK},
    Row{.encoded = rasm_rhino_point_style{13}, .decoded = RPS_PIN},
    Row{.encoded = rasm_rhino_point_style{14}, .decoded = RPS_ARROW_TAIL_OFF_POINT},
    Row{.encoded = rasm_rhino_point_style{15}, .decoded = RPS_ARROW_TIP_OFF_POINT},
    Row{.encoded = rasm_rhino_point_style{16}, .decoded = RPS_DIAMOND},
    Row{.encoded = rasm_rhino_point_style{17}, .decoded = RPS_DIAMOND_CONTROL_POINT},
    Row{.encoded = rasm_rhino_point_style{50}, .decoded = RPS_VARIABLE_DOT},
    Row{.encoded = rasm_rhino_point_style{51}, .decoded = RPS_ROUND_DOT},
    Row{.encoded = rasm_rhino_point_style{1000}, .decoded = RPS_SQUARE},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto screen_box_of(const Reader& reader, const ON_Xform& device) -> ON_BoundingBox;

auto add_candidates(Evaluation& evaluation, std::span<const Reader> run, CRhinoDisplayPipeline& pipeline, const View_canvas& canvas, const ON_4iRect& port, Clock::time_point now) -> void;

auto resolve_candidates(std::span<std::reference_wrapper<Candidate>> board) -> void;

auto declutter(const State& state, List& drawing, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void;

auto draw_labels(const List_snapshot& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> void;

auto measure(ON_wString text, const Rows& rows, const rasm_rhino_style& row, double size, double dpi) -> Run;

inline auto dpi_of(const CRhinoDisplayPipeline& pipeline) -> double { return static_cast<double>(pipeline.DpiScale()); }

auto rectangle_of(const ON_BoundingBox& box) -> ON_4fRect;

auto pixels_of(std::array<double, 4> edges) -> std::optional<ON_4iRect>;

auto pixels_of(const ON_4fRect& rectangle) -> ON_4iRect;

auto outline(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void;

auto shade(viewport::State& state, const CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void;

auto write(const CRhinoDisplayPipeline& pipeline, const Run& run, ON_2dPoint at, double angle, const Look& look) -> void;

auto anchor_of(const Run& run, ON_2dPoint at, double angle, const rasm_rhino_style& row, double dpi) -> Anchor;

auto label(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Look& look, bool focused) -> void;

auto blit(List& list, viewport::State& state, const rasm_rhino_image& image, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void;

}
