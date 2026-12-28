#pragma once

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>

#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/widgets/lists/display_lists.h"

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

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

// --- [TYPES] ---------------------------------------------------------------------------

struct Clock : std::chrono::steady_clock {
    static auto after(time_point since, double seconds) noexcept -> time_point {
        const std::chrono::duration<double> span{seconds};
        return span < time_point::max() - since ? since + std::chrono::duration_cast<duration>(span) : time_point::max();
    }

    static auto elapsed(time_point since, time_point now) noexcept -> double { return std::chrono::duration<double>(std::max(now - since, duration::zero())).count(); }
};

struct Evaluation;
struct List_snapshot;
class Reader;
struct View;

struct Dash {
    std::span<const double> lengths{};
    std::span<const double> previous{};
    double transition{1.0};

    template <std::floating_point Length = float>
    auto pixels(double dpi) const {
        const bool continuous = previous.empty() || lengths.empty() || previous.size() == lengths.size();
        const double progress = std::min(std::max(transition, 0.0), 1.0);
        const auto from = progress < 1.0 && continuous ? previous : lengths;
        const auto to = continuous && progress > 0.0 ? lengths : from;
        return std::views::indices(std::max(from.size(), to.size())) | std::views::transform([from, to, progress, dpi](std::size_t index) {
            return static_cast<Length>(dpi * std::lerp(from.empty() ? 0.0 : from[index], to.empty() ? 0.0 : to[index], progress));
        });
    }
};

struct Resolved_style {
    std::reference_wrapper<const rhino_style> row;
    ON_Color fill;
    ON_Color stroke;
    ON_Color ink;
    ON_Color halo;
    double width;
    double opacity;
    double extent;
    double inner;
    std::array<double, 4> corners;
    double font_size;
    double dpi;
    double halo_width;
    Dash dash{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto transition_of(const rhino_transition& transition) -> std::expected<rhino_transition, values::Rhino_error>;

// --- [STATES]

auto span_of(const rhino_transition& transition) -> double;

auto progress(const rhino_transition& transition, double duration, Clock::time_point since, Clock::time_point now) -> std::optional<double>;

auto entry_of(const Reader& reader, const rhino_style& row, rhino_style_state state, Clock::time_point now) -> std::optional<double>;

auto engaged(const Reader& reader) -> bool;

auto approached(const List_snapshot& list, Evaluation& evaluation, const ON_2dPoint& pointer) -> bool;

auto show(const Reader& reader, const View& view, Clock::time_point now) -> void;

// --- [LOOKS]

inline auto with_opacity(ON_Color color, double opacity) -> ON_Color {
    color.SetFractionalAlpha(1.0 - ((1.0 - color.FractionAlpha()) * std::clamp(opacity, 0.0, 1.0)));
    return color;
}

inline auto lerp(const ON_Color& from, const ON_Color& to, double time) -> ON_Color {
    ON_4fColor blended{from};
    blended.BlendTo(static_cast<float>(time), ON_4fColor{to});
    return static_cast<ON_Color>(blended);
}

inline auto visible(const ON_Color& color) -> bool { return color.FractionAlpha() < 1.0; }

inline auto painted(const ON_Color& color, double opacity) -> std::optional<ON_Color> {
    const ON_Color faded = with_opacity(color, opacity);
    return visible(faded) ? std::optional{faded} : std::nullopt;
}

inline auto shades(const CDisplayPipelineMaterial& material, const ON_Color& fill, const ON_Xform& model) -> bool {
    return visible(fill) && (material.m_FrontMaterial.m_textures.Count() == 0 || model.IsSimilarity() != 0);
}

inline auto pixel_length(const Resolved_style& style, double length) -> float { return static_cast<float>(length * style.dpi); }

auto color_at(const Reader& reader, rhino_range components, rhino_color color) -> ON_Color;

auto resolved_style_of(const Reader& reader, Clock::time_point now) -> Resolved_style;

auto resolved_style_of(const Reader& reader, std::uint32_t style, rhino_style_state state, Clock::time_point now) -> Resolved_style;

auto readout_style_of(const Reader& reader, Clock::time_point now) -> Resolved_style;

auto fade(Resolved_style style, double opacity) -> Resolved_style;

auto resolved_style_of(const List_snapshot& list, Evaluation& evaluation, std::uint32_t style, rhino_style_state state) -> Resolved_style;

// --- [TEXT]

auto readout_state_of(const Reader& reader) -> rhino_style_state;

}
