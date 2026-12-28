#include <metal_stdlib>

#include "graphics/shading/color/blending.h"
#include "marks.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool identity_stated [[function_constant(chart_constant_identified)]];
constant bool crowding_stated [[function_constant(chart_constant_crowded)]];
constant bool identified = is_function_constant_defined(identity_stated) && identity_stated;
constant bool crowded = is_function_constant_defined(crowding_stated) && crowding_stated;

// --- [TYPES] ---------------------------------------------------------------------------

struct Mark_vertex {
    float4 position [[position]];
    float4 fill [[flat]];
    float2 local;
    float radius [[flat]];
    float strength [[flat]];
    uint shape [[flat]];
    uint row [[flat]];
};

struct Bar_vertex {
    float4 position [[position]];
    float4 interval [[flat]];
    float4 fill [[flat]];
    float2 at;
    float opacity [[flat]];
    uint row [[flat]];
};

struct Drawn {
    float4 color [[color(0)]];
    uint row [[color(1), function_constant(identified)]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace charts {

constexpr constant float4 nowhere(2.0F, 2.0F, 0.0F, 1.0F);

struct Passing {
    float progress;
    float shown;

    static auto between(const bool earlier, const bool now, const float progress) -> Passing {
        return {earlier && now ? progress : float(now), earlier && now ? 1.0F : now ? progress : earlier ? 1.0F - progress : 0.0F};
    }

    template <typename Read>
    auto operator()(const Read read) const -> decltype(read(false)) {
        return progress >= 1.0F ? read(false) : progress <= 0.0F ? read(true) : metal::mix(read(true), read(false), progress);
    }
};

template <auto Member, typename Record>
[[gnu::always_inline]] static inline auto answered(const constant Record& settings, const Passing passing, const uint row) -> float4 {
    return passing([&](const bool earlier) { return channel_answer((earlier ? settings.earlier : settings.rows).*Member, row); });
}

template <typename Contour>
[[gnu::always_inline]] static inline auto outlined(
    const float area, const Contour contour, const metal::float2x2 step, const float4 fill, const float4 outline, const float width, const uint row, const uint held) -> Drawn {
    const float line = width > 0.0F ? contour().outlined(width).turned(metal::transpose(step)).area() : 0.0F;
    return {source_over(fill * area, outline * line), metal::max(area, line) >= 0.5F ? row + 1U : held};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MARKS]

[[vertex]] auto chart_marks_vertex(const constant chart_marks& settings [[buffer(0)]],
    const device chart_shape* const shapes [[buffer(1)]],
    const device chart_bin* const bins [[buffer(2), function_constant(crowded)]],
    const uint corner [[vertex_id]],
    const uint row [[instance_id]]) -> Mark_vertex {
    const chart_frame frame = settings.frame;
    const charts::Page page(settings.page);
    const auto columns = [&](const bool earlier) -> const constant chart_mark_columns& { return earlier ? settings.earlier : settings.rows; };
    const auto placed = [&](const bool earlier) {
        const constant chart_mark_columns& held = columns(earlier);
        return float2(value_scale_share(frame.across, charts::column_value(held.across, row)), value_scale_share(frame.up, charts::column_value(held.up, row)));
    };
    const bool moving = settings.progress < 1.0F;
    const float2 now = placed(false);
    const float2 before = moving ? placed(true) : now;
    const auto passing = charts::Passing::between(present(before), present(now), settings.progress);
    const float2 shares = passing([&](const bool earlier) { return earlier ? before : now; });
    const float2 center(chart_frame_point(frame, shares.x, shares.y));
    const float radius = charts::answered<&chart_mark_columns::radius>(settings, passing, row).x;
    const auto thinned = [&] {
        const charts::Lattice lattice(settings.lattice);
        const uint cell = lattice.index(lattice.place(frame, shares));
        const float rows = cell != ~0U ? float(bins[cell].count) : 0.0F;
        return (1.0F - chart_handover_share(settings.crowding, rows)) / (1.0F + settings.crowding.thinning * metal::max(rows - 1.0F, 0.0F));
    };
    const auto drawn = [&] {
        const float strength = passing.shown * metal::saturate(charts::answered<&chart_mark_columns::opacity>(settings, passing, row).x) * (crowded ? thinned() : 1.0F);
        const uint shape = uint(metal::max(charts::column_value(columns(passing.progress <= 0.0F).shape, row), 0.0F)) % settings.shapes;
        const float2 extent = radius * charts::shape_extent(shapes[shape]);
        const float reach = metal::max(extent.x, extent.y) * (shapes[shape].arm > 0.0F ? M_SQRT2_F : 1.0F) + 0.5F * settings.outline_width + page.pixel(center);
        const float2 local = reach * (2.0F * quad_corner(corner) - 1.0F);
        const float2 at = center + rotation(charts::answered<&chart_mark_columns::turn>(settings, passing, row).x) * local;
        return Mark_vertex{
            strength > 0.0F ? page.at(at) : charts::nowhere, page.ink(charts::answered<&chart_mark_columns::color>(settings, passing, row)) * strength, local, radius, strength, shape, row
        };
    };
    return passing.shown > 0.0F && radius > 0.0F ? drawn() : Mark_vertex{charts::nowhere, float4(0.0F), float2(0.0F), 0.0F, 0.0F, 0U, row};
}

[[fragment]] auto chart_marks_fragment(const Mark_vertex input [[stage_in]],
    const uint held [[color(1), function_constant(identified)]],
    const constant chart_marks& settings [[buffer(0)]],
    const device chart_shape* const shapes [[buffer(1)]]) -> Drawn {
    const chart_shape shape = shapes[input.shape];
    const metal::float2x2 upright = metal::float2x2(1.0F, 0.0F, 0.0F, -1.0F) * rotation(-shape.turn);
    const metal::float2x2 step = upright * metal::float2x2(metal::dfdx(input.local), metal::dfdy(input.local));
    const float2 at = upright * input.local;
    const float4 outline = charts::Page(settings.page).ink(settings.outline) * input.strength;
    return charts::shape_drawn(shape, input.radius, [&](const auto figure, const Shape_bounds bounds) {
        const auto contour = [&] { return Shape_contour::of(figure, at); };
        return charts::outlined(shape_coverage(figure, at, bounds, step), contour, step, input.fill, outline, settings.outline_width, input.row, identified ? held : 0U);
    });
}

// --- [BARS]

[[vertex]] auto chart_bars_vertex(const constant chart_bars& settings [[buffer(0)]], const uint corner [[vertex_id]], const uint row [[instance_id]]) -> Bar_vertex {
    const chart_frame frame = settings.frame;
    const charts::Page page(settings.page);
    const auto columns = [&](const bool earlier) -> const constant chart_bar_columns& { return earlier ? settings.earlier : settings.rows; };
    const auto valued = [&](const bool earlier) {
        const constant chart_bar_columns& held = columns(earlier);
        return float4(charts::column_value(held.across_low, row), charts::column_value(held.up_low, row), charts::column_value(held.across_high, row), charts::column_value(held.up_high, row));
    };
    const auto placed = [&](const float4 values) {
        return float4(value_scale_share(frame.across, values.x), value_scale_share(frame.up, values.y), value_scale_share(frame.across, values.z), value_scale_share(frame.up, values.w));
    };
    const bool moving = settings.progress < 1.0F;
    const float4 now = valued(false);
    const float4 before = moving ? valued(true) : now;
    const auto passing = charts::Passing::between(present(before), present(now), settings.progress);
    const float4 interval = passing([&](const bool earlier) { return placed(earlier ? before : now); });
    const auto colored = [&](const bool earlier) {
        const constant chart_bar_columns& held = columns(earlier);
        const float4 values = earlier ? before : now;
        return settings.follow == chart_follow_rise ? charts::channel_colors(held.color).at(values.w - values.y) : charts::channel_answer(held.color, row);
    };
    const auto drawn = [&] {
        const charts::Interval bar = charts::Interval::of(frame, {packed_float2(interval.xy), packed_float2(interval.zw)}, settings.edge);
        const float opacity = passing.shown * metal::saturate(charts::answered<&chart_bar_columns::opacity>(settings, passing, row).x);
        const float2 at = bar.bounds(quad_corner(corner), 0.5F * settings.outline_width + page.pixel(bar.page(float2(bar.middle, 0.0F))));
        const float4 fill = settings.follow < chart_follow_across ? passing(colored) : float4(0.0F);
        return Bar_vertex{opacity > 0.0F ? page.at(at) : charts::nowhere, interval, fill, at, opacity, row};
    };
    return passing.shown > 0.0F ? drawn() : Bar_vertex{charts::nowhere, float4(0.0F), float4(0.0F), float2(0.0F), 0.0F, row};
}

[[fragment]] auto chart_bars_fragment(const Bar_vertex input [[stage_in]], const uint held [[color(1), function_constant(identified)]], const constant chart_bars& settings [[buffer(0)]]) -> Drawn {
    const chart_frame frame = settings.frame;
    const charts::Page page(settings.page);
    const metal::float2x2 moved(metal::dfdx(input.at), metal::dfdy(input.at));
    const charts::Interval bar = charts::Interval::of(frame, {packed_float2(input.interval.xy), packed_float2(input.interval.zw)}, settings.edge);
    const float2 local = bar.local(input.at);
    const metal::float2x2 step(bar.local(input.at + moved[0]) - local, bar.local(input.at + moved[1]) - local);
    const float2 shares = charts::shares_at(frame, input.at);
    const auto running = [&] {
        const Value_colors colors = charts::channel_colors(settings.rows.color);
        const bool upward = settings.follow == chart_follow_up;
        const auto share = [&](const float2 held_shares) {
            return upward ? value_scale_share_from(colors.scale, frame.up, held_shares.y) : value_scale_share_from(colors.scale, frame.across, held_shares.x);
        };
        const float center = share(shares);
        const auto change = [&](const float2 way) { return metal::abs(share(charts::shares_beside(frame, shares, input.at + way)) - center); };
        return colors.over(center, change(moved[0]) + change(moved[1]));
    };
    const float4 straight = settings.follow < chart_follow_across ? input.fill : running();
    const auto lit = [&] {
        const chart_cushion cushion = settings.cushions[input.row];
        const float3 normal = slope_normal(float2(cushion.slope) + float2(cushion.curvature) * shares);
        return metal::mix(settings.ambient, 1.0F, metal::saturate(metal::dot(normal, float3(settings.light))));
    };
    const float light = settings.cushions != nullptr ? lit() : 1.0F;
    const float4 fill = page.ink(float4(straight.rgb * light, straight.a)) * input.opacity;
    const auto contour = [&] { return bar.contour(local); };
    return charts::outlined(bar.coverage(local, step), contour, step, fill, page.ink(settings.outline) * input.opacity, settings.outline_width, input.row, identified ? held : 0U);
}
