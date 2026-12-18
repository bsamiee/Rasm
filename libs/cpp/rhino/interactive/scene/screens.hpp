#pragma once

#include <array>
#include <functional>
#include <optional>
#include <span>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::scene {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr values::Correspondence point_styles{
    values::Row{.encoded = rhino_point_style{0}, .decoded = RPS_SQUARE},
    values::Row{.encoded = rhino_point_style{1}, .decoded = RPS_CONTROL_POINT},
    values::Row{.encoded = rhino_point_style{2}, .decoded = RPS_ACTIVE_POINT},
    values::Row{.encoded = rhino_point_style{3}, .decoded = RPS_X},
    values::Row{.encoded = rhino_point_style{4}, .decoded = RPS_CIRCLE},
    values::Row{.encoded = rhino_point_style{5}, .decoded = RPS_ROUND_CONTROL_POINT},
    values::Row{.encoded = rhino_point_style{6}, .decoded = RPS_ROUND_ACTIVE_POINT},
    values::Row{.encoded = rhino_point_style{7}, .decoded = RPS_TRIANGLE},
    values::Row{.encoded = rhino_point_style{8}, .decoded = RPS_HEART},
    values::Row{.encoded = rhino_point_style{9}, .decoded = RPS_CHEVRON},
    values::Row{.encoded = rhino_point_style{10}, .decoded = RPS_CLOVER},
    values::Row{.encoded = rhino_point_style{11}, .decoded = RPS_TAG},
    values::Row{.encoded = rhino_point_style{12}, .decoded = RPS_ASTERISK},
    values::Row{.encoded = rhino_point_style{13}, .decoded = RPS_PIN},
    values::Row{.encoded = rhino_point_style{14}, .decoded = RPS_ARROW_TAIL_OFF_POINT},
    values::Row{.encoded = rhino_point_style{15}, .decoded = RPS_ARROW_TIP_OFF_POINT},
    values::Row{.encoded = rhino_point_style{16}, .decoded = RPS_DIAMOND},
    values::Row{.encoded = rhino_point_style{17}, .decoded = RPS_DIAMOND_CONTROL_POINT},
    values::Row{.encoded = rhino_point_style{50}, .decoded = RPS_VARIABLE_DOT},
    values::Row{.encoded = rhino_point_style{51}, .decoded = RPS_ROUND_DOT},
    values::Row{.encoded = rhino_point_style{1000}, .decoded = RPS_SQUARE}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto view_in(View view, const ON_Xform& model) -> View;

auto screen_box_of(const Reader& reader, const ON_Xform& device) -> ON_BoundingBox;

auto resolve_candidates(std::span<std::reference_wrapper<Candidate>> board, std::span<const Cover> covers, const View& view) -> void;

auto declutter(const Scene& state, List& drawing, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void;

auto draw_labels(const List_snapshot& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, viewport::Displays& drawings, const Selection& selection, Clock::time_point now) -> void;

auto measure(std::span<const Word> words, const Rows& rows, const rhino_style& row, double size, double dpi, bool railed = false) -> Run;

inline auto dpi_of(const CRhinoDisplayPipeline& pipeline) -> double { return static_cast<double>(pipeline.DpiScale()); }

auto rectangle_of(const ON_BoundingBox& box) -> ON_4fRect;

auto pixels_of(std::array<double, 4> edges) -> std::optional<ON_4iRect>;

auto pixels_of(const ON_4fRect& rectangle) -> ON_4iRect;

auto write(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Look& look) -> void;

auto plate_of(const Run& run, const rhino_style& row, double dpi) -> ON_BoundingBox;

auto shifted(ON_2dPoint at, double angle, ON_2dVector shift) -> ON_2dPoint;

auto anchor_of(const Run& run, ON_2dPoint at, double angle, const rhino_style& row, double dpi) -> Anchor;

auto draw_panel(CRhinoDisplayPipeline& pipeline, const ON_4fRect& box, const Look& look, std::optional<viewport::Displays&> drawings) -> void;

auto label(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Look& look, bool focused, std::optional<viewport::Displays&> drawings) -> void;

auto blit(viewport::Displays& state, const rhino_image& image, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void;

}
