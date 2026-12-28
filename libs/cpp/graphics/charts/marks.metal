#include <metal_stdlib>

#include "graphics/shading/color/blending.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "marks.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Mark_vertex {
    float4 position [[position]];
    float4 fill [[flat]];
    float2 local;
    float3 bounds [[flat]];
    float strength [[flat]];
    uint shape [[flat]];
};

struct Bar_vertex {
    float4 position [[position]];
    float4 interval [[flat]];
    float4 fill [[flat]];
    float2 at;
    float opacity [[flat]];
    uint row [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace graphics::charts {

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
static inline auto answered(const constant Record& settings, const device field_knot* const knots, const Passing passing, const uint row) -> float4 {
    return passing([&](const bool earlier) { return channel_answer((earlier ? settings.earlier : settings.rows).*Member, knots, row); });
}

static inline auto placed(const chart_frame frame, const constant chart_rows& rows, const uint row) -> float4 {
    const auto across = [&](const chart_column column) { return shading_value_scale_share(frame.across, column_value(column, row)); };
    const auto up = [&](const chart_column column) { return shading_value_scale_share(frame.up, column_value(column, row)); };
    return row < rows.count ? float4(across(rows.across), up(rows.up), across(rows.across_end), up(rows.up_end)) : float4(NAN);
}

struct Placed_mark {
    Passing passing;
    float2 center;
    Shape_bounds bounds;
    float strength;
    float reach;
    uint shape;

    static auto of(const constant chart_marks& settings, const device field_knot* const knots, const device chart_shape* const shapes, const device chart_bin* const bins, const uint row)
        -> Placed_mark {
        const chart_frame frame = settings.frame;
        const bool crowds = settings.crowding.handover[1] > 0.0F || settings.crowding.thinning > 0.0F;
        const float2 now = placed(frame, settings.rows, row).xy;
        const float2 before = settings.progress < 1.0F ? placed(frame, settings.earlier, row).xy : now;
        const auto between = Passing::between(present(before), present(now), settings.progress);
        const float2 shares = between([&](const bool earlier) { return earlier ? before : now; });
        const float2 place(chart_frame_point(frame, shares.x, shares.y));
        const auto thinned = [&] {
            const Lattice lattice(settings.lattice);
            const uint cell = lattice.index(lattice.place(frame, shares));
            const float rows = cell != ~0U ? counted_rows(lattice.held, uint2(cell % lattice.held.columns, cell / lattice.held.columns), bins) : 0.0F;
            return (1.0F - chart_handover_share(settings.crowding, rows)) / (1.0F + settings.crowding.thinning * metal::max(rows - 1.0F, 0.0F));
        };
        const auto drawn = [&] {
            const float size = answered<&chart_rows::radius>(settings, knots, between, row).x;
            const chart_column figures = between.progress <= 0.0F ? settings.earlier.shape : settings.rows.shape;
            const uint figure = uint(metal::max(column_value(figures, row), 0.0F)) % settings.shapes;
            const Shape_bounds measured = shape_bounds(shapes[figure], size);
            const float2 extent = measured.half_size;
            const bool boxed = shapes[figure].ink > 0.0F || shapes[figure].arm > 0.0F;
            const float farthest = (boxed ? metal::length(extent) : metal::max(extent.x, extent.y)) + 0.5F * settings.outline_width;
            const float ink = between.shown * metal::saturate(answered<&chart_rows::opacity>(settings, knots, between, row).x);
            return Placed_mark{between, place, measured, size > 0.0F && ink > 0.0F ? ink * (crowds ? thinned() : 1.0F) : 0.0F, farthest, figure};
        };
        return between.shown > 0.0F ? drawn() : Placed_mark{between, place, {}, 0.0F, 0.0F, 0U};
    }

    auto seen(const Page page) const thread -> bool {
        const float2 around(reach + page.pixel(center));
        const float4 middle = page.at(center);
        const float4 across = metal::abs(page.clip[0]) * around.x + metal::abs(page.clip[1]) * around.y;
        return strength > 0.0F && middle.w + across.w > 0.0F && metal::all(metal::abs(middle.xy) - across.xy <= middle.w + across.w);
    }
};

template <typename Contour>
static inline auto outlined(const float area, const Contour contour, const metal::float2x2 step, const float4 fill, const float4 outline, const float width) -> float4 {
    const float line = width > 0.0F ? contour().outlined(width).turned(metal::transpose(step)).area() : 0.0F;
    return source_over(fill * area, outline * line);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MARKS]

[[kernel]] void chart_marks_seen(device uint* const seen [[buffer(0)]],
    const device field_knot* const knots [[buffer(1)]],
    const device chart_shape* const shapes [[buffer(2)]],
    const device chart_bin* const bins [[buffer(3)]],
    const constant chart_marks& settings [[buffer(4)]]) {
    const uint row = grid_index().x;
    seen[row] = uint(graphics::charts::Placed_mark::of(settings, knots, shapes, bins, row).seen(graphics::charts::Page(settings.page)));
}

[[kernel]] void chart_marks_counted(device metal::packed_uint4& arguments [[buffer(0)]], const device uint* const sums [[buffer(1)]], const constant uint& count [[buffer(2)]]) {
    arguments = metal::packed_uint4(4U, sums[count], 0U, 0U);
}

[[vertex]] auto chart_marks_vertex(const device field_knot* const knots [[buffer(0)]],
    const device chart_shape* const shapes [[buffer(1)]],
    const device chart_bin* const bins [[buffer(2)]],
    const device uint* const rows [[buffer(3)]],
    const constant chart_marks& settings [[buffer(4)]],
    const uint corner [[vertex_id]],
    const uint instance [[instance_id]]) -> Mark_vertex {
    const uint row = rows[instance];
    const graphics::charts::Page page(settings.page);
    const auto mark = graphics::charts::Placed_mark::of(settings, knots, shapes, bins, row);
    const float2 local = (mark.reach + page.pixel(mark.center)) * (2.0F * quad_corner(corner) - 1.0F);
    const float2 at = mark.center + rotation(graphics::charts::answered<&chart_rows::turn>(settings, knots, mark.passing, row).x) * local;
    return {
        page.at(at),
        page.ink(graphics::charts::answered<&chart_rows::color>(settings, knots, mark.passing, row)) * mark.strength,
        local,
        float3(mark.bounds.half_size, mark.bounds.filled),
        mark.strength,
        mark.shape
    };
}

[[fragment]] auto chart_marks_fragment(
    const Mark_vertex input [[stage_in]], const metal::texture2d<float> atlas [[texture(0)]], const device chart_shape* const shapes [[buffer(1)]], const constant chart_marks& settings [[buffer(4)]])
    -> float4 {
    const chart_shape shape = shapes[input.shape];
    const metal::float2x2 upright = metal::float2x2(1.0F, 0.0F, 0.0F, -1.0F) * rotation(-shape.turn);
    const metal::float2x2 step = upright * metal::float2x2(metal::dfdx(input.local), metal::dfdy(input.local));
    const float2 at = upright * input.local;
    const float4 outline = graphics::charts::Page(settings.page).ink(settings.outline) * input.strength;
    const auto traced = [&] {
        const float4 tile(shape.tile);
        const float2 scale = 2.0F * input.bounds.xy / tile.zw;
        const float2 texel = 0.5F * tile.zw + at * float2(1.0F, -1.0F) / scale;
        const auto distance = [&](const float2 location) {
            const float2 within = metal::clamp(location, float2(0.5F), tile.zw - 0.5F);
            const float3 levels = atlas.sample(edge_linear, tile.xy + within).rgb;
            return metal::median3(levels.x, levels.y, levels.z) + metal::length(location - within);
        };
        const auto slope = [&](const float2 delta) { return distance(texel + delta) - distance(texel - delta); };
        const float2 normal = safe_normalize(float2(slope(float2(0.5F, 0.0F)), -slope(float2(0.0F, 0.5F))));
        const float2 gradient = normal / scale;
        const float unit = safe_div(1.0F, metal::length(gradient), metal::min(scale.x, scale.y));
        const Shape_contour edge{distance(texel) * unit, gradient * unit};
        return graphics::charts::outlined(edge.turned(metal::transpose(step)).area(), [&] { return edge; }, step, input.fill, outline, settings.outline_width);
    };
    return shape.ink > 0.0F ? (metal::is_null_texture(atlas) ? float4(0.0F) : traced()) : graphics::charts::shape_drawn(shape, input.bounds.xy, [&](const auto figure) {
        const auto contour = [&] { return Shape_contour::of(figure, at); };
        return graphics::charts::outlined(shape_coverage(figure, at, Shape_bounds{input.bounds.xy, input.bounds.z}, step), contour, step, input.fill, outline, settings.outline_width);
    });
}

// --- [BARS]

[[vertex]] auto chart_bars_vertex(
    const device field_knot* const knots [[buffer(0)]], const constant chart_bars& settings [[buffer(2)]], const uint corner [[vertex_id]], const uint row [[instance_id]]) -> Bar_vertex {
    const chart_frame frame = settings.frame;
    const graphics::charts::Page page(settings.page);
    const float4 now = graphics::charts::placed(frame, settings.rows, row);
    const float4 before = settings.progress < 1.0F ? graphics::charts::placed(frame, settings.earlier, row) : now;
    const auto passing = graphics::charts::Passing::between(present(before), present(now), settings.progress);
    const float4 interval = passing([&](const bool earlier) { return earlier ? before : now; });
    const auto colored = [&](const bool earlier) {
        const constant chart_rows& held = earlier ? settings.earlier : settings.rows;
        const auto rise = [&] { return graphics::charts::column_value(held.up_end, row) - graphics::charts::column_value(held.up, row); };
        return settings.follow == chart_follow_rise ? graphics::charts::channel_colors(held.color, knots).at(rise()) : graphics::charts::channel_answer(held.color, knots, row);
    };
    const auto drawn = [&] {
        const graphics::charts::Interval bar = graphics::charts::Interval::of(frame, {packed_float2(interval.xy), packed_float2(interval.zw)}, settings.edge);
        const float opacity = passing.shown * metal::saturate(graphics::charts::answered<&chart_rows::opacity>(settings, knots, passing, row).x);
        const float2 at = bar.bounds(quad_corner(corner), metal::max(0.5F * settings.outline_width, settings.glow.radius) + page.pixel(bar.page(float2(bar.middle, 0.0F))));
        const float4 fill = settings.follow < chart_follow_across ? passing(colored) : float4(0.0F);
        return Bar_vertex{opacity > 0.0F ? page.at(at) : graphics::charts::nowhere, interval, fill, at, opacity, row};
    };
    return passing.shown > 0.0F ? drawn() : Bar_vertex{graphics::charts::nowhere, float4(0.0F), float4(0.0F), float2(0.0F), 0.0F, row};
}

[[fragment]] auto chart_bars_fragment(const Bar_vertex input [[stage_in]],
    const device field_knot* const knots [[buffer(0)]],
    const device chart_cushion* const cushions [[buffer(1)]],
    const constant chart_bars& settings [[buffer(2)]]) -> float4 {
    const chart_frame frame = settings.frame;
    const graphics::charts::Page page(settings.page);
    const metal::float2x2 moved(metal::dfdx(input.at), metal::dfdy(input.at));
    const graphics::charts::Interval bar = graphics::charts::Interval::of(frame, {packed_float2(input.interval.xy), packed_float2(input.interval.zw)}, settings.edge);
    const float2 local = bar.local(input.at);
    const metal::float2x2 step(bar.local(input.at + moved[0]) - local, bar.local(input.at + moved[1]) - local);
    const float2 shares = graphics::charts::shares_at(frame, input.at);
    const auto running = [&] {
        const Value_colors colors = graphics::charts::channel_colors(settings.rows.color, knots);
        const bool upward = settings.follow == chart_follow_up;
        const auto share = [&](const float2 held_shares) {
            return upward ? shading_value_scale_share_from(colors.scale, frame.up, held_shares.y) : shading_value_scale_share_from(colors.scale, frame.across, held_shares.x);
        };
        const float center = share(shares);
        const auto change = [&](const float2 way) { return metal::abs(share(graphics::charts::shares_beside(frame, shares, input.at + way)) - center); };
        return colors.over(center, change(moved[0]) + change(moved[1]));
    };
    const float4 straight = settings.follow < chart_follow_across ? input.fill : running();
    const auto lit = [&] {
        const chart_cushion cushion = cushions[input.row];
        const float3 normal = slope_normal(float2(cushion.slope) + float2(cushion.curvature) * shares);
        return metal::mix(settings.ambient, 1.0F, metal::saturate(metal::dot(normal, float3(settings.light))));
    };
    const float light = settings.ambient < 1.0F ? lit() : 1.0F;
    const float4 fill = page.ink(float4(straight.rgb * light, straight.a)) * input.opacity;
    const auto contour = [&] { return bar.contour(local); };
    const chart_glow glow = settings.glow;
    const auto shed = [&] {
        const float away = metal::saturate(metal::max(contour().distance, 0.0F) / glow.radius);
        return glow.strength * metal::exp2(-glow.falloff * away) * (1.0F - metal::smoothstep(0.75F, 1.0F, away));
    };
    const float around = glow.radius > 0.0F ? shed() : 0.0F;
    const float4 drawn = graphics::charts::outlined(bar.coverage(local, step), contour, step, fill, page.ink(settings.outline) * input.opacity, settings.outline_width);
    return drawn + (1.0F - drawn.a) * around * fill;
}
