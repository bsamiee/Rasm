#pragma once

#ifdef __METAL_VERSION__

#include "../shading/primitives.h"
#include "bezier.h"
#include "paths.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SAMPLES]

struct Pixel_samples {
    static constexpr constant uint width = vector_sample_columns;
    static constexpr constant uint height = vector_sample_rows;
    static constexpr constant uint groups = 4U;

    metal::array<uint4, groups> rows;

    template <typename Row>
    static auto of(const Row row) -> Pixel_samples {
        return {{{row(0U), row(1U), row(2U), row(3U)}}};
    }

    static auto whole() -> Pixel_samples {
        return of([](const uint) { return uint4(~0U); });
    }

    static auto read(const device uint* const words) -> Pixel_samples {
        return of([&](const uint group) {
            const uint4 indices = row_indices(group);
            return uint4(words[indices.x], words[indices.y], words[indices.z], words[indices.w]);
        });
    }

    static auto row_indices(const uint group) -> uint4 { return uint4(0U, 1U, 2U, 3U) + groups * group; }

    static auto down(const uint group) -> float4 { return (float4(row_indices(group)) + 0.5F) / float(height); }

    template <typename Word, typename Point>
    static auto begins(const Point at, const Word row) -> Word {
        const Point shift = Point(metal::reverse_bits(row)) * 0x1p-32F + 0.5F / float(height);
        return Word(metal::clamp(metal::ceil(metal::fma(at, Point(width), -shift)), 0.0F, float(width)));
    }

    static auto beyond(const float4 at, const uint group) -> uint4 {
        const uint4 first = begins(at, row_indices(group));
        return metal::select(uint4(~0U) << (first % width), uint4(0U), first == width);
    }

    auto shared(const Pixel_samples other) const -> Pixel_samples {
        return of([&](const uint group) { return rows[group] & other.rows[group]; });
    }

    auto any() const -> bool { return metal::any((rows[0U] | rows[1U] | rows[2U] | rows[3U]) != 0U); }

    auto area() const -> float {
        const uint4 counts = fold(Steps<groups>(), uint4(0U), [&](const uint group, const uint4 sum) { return sum + metal::popcount(rows[group]); });
        return float(counts.x + counts.y + counts.z + counts.w) / float(width * height);
    }
};

// --- [SEGMENTS]

struct Pixel_segment {
    Quadratic_arc arc;
    float2 rows;
    float crossing;
    float2 turn;

    Pixel_segment(const vector_segment segment, const float2 pixel) {
        const float2 from = float2(segment.start) - pixel;
        const float2 to = float2(segment.end) - pixel;
        const float entry = segment.crossing - pixel.y;
        const float2 down(metal::min(from.y, to.y), metal::max(from.y, to.y));
        const bool inside = metal::isnan(segment.crossing);
        arc = {from, float2(segment.control) - pixel, to};
        turn = metal::sign(to - from);
        crossing = inside ? INFINITY : entry;
        rows = inside ? down : turn.x * turn.y > 0.0F ? float2(metal::max(down.x, entry), down.y) : float2(down.x, metal::min(down.y, entry));
    }

    auto left() const -> bool { return metal::max(arc.start.x, arc.end.x) <= 0.0F; }

    auto right() const -> bool { return metal::min(arc.start.x, arc.end.x) >= 1.0F; }

    auto spanning() const -> bool { return left() && rows.x <= 0.0F && rows.y >= 1.0F; }

    auto settled() const -> bool {
        const bool absent = right() || rows.x >= rows.y || rows.y <= 0.0F || rows.x >= 1.0F;
        return (absent || spanning()) && (crossing <= 0.0F || crossing >= 1.0F);
    }

    auto whole() const -> int { return (spanning() ? int(turn.y) : 0) - (crossing <= 0.0F ? int(turn.x) : 0); }

    auto winding(const float2 at) const -> int {
        const auto passed = [&] { return arc.at(arc.parameters(1U, float4(at.y)).x).x <= at.x; };
        return (at.y >= rows.x && at.y < rows.y && passed() ? int(turn.y) : 0) - (at.y >= crossing ? int(turn.x) : 0);
    }

    auto touches() const -> bool {
        const auto entered = [&] {
            const float2 ends = arc.parameters(1U, float4(0.0F, 1.0F, 0.0F, 1.0F)).xy;
            const float2 across(arc.at(ends.x).x, arc.at(ends.y).x);
            return metal::max(across.x, across.y) > 0.0F && metal::min(across.x, across.y) < 1.0F;
        };
        return !left() && !right() && metal::min(arc.start.y, arc.end.y) < 1.0F && metal::max(arc.start.y, arc.end.y) > 0.0F && entered();
    }

    auto inner_ends() const -> uint {
        const auto inside = [](const float2 at) { return uint(metal::all(at > 0.0F && at < 1.0F)); };
        return inside(arc.start) + inside(arc.end);
    }

    auto area() const -> float {
        const float2 span = metal::saturate(rows);
        const auto partial = [&] {
            const float4 cuts = Quadratic_arc::parameters(arc.start.yyxx, arc.control.yyxx, arc.end.yyxx, float4(span, 0.0F, 1.0F));
            const float2 range(metal::min(cuts.x, cuts.y), metal::max(cuts.x, cuts.y));
            const float2 sides = metal::clamp(cuts.zw, range.x, range.y);
            const float beside = metal::abs(arc.at(sides.x).y - arc.at(turn.x >= 0.0F ? range.x : range.y).y);
            const float half_width = 0.5F * (sides.y - sides.x);
            const float node = half_width * (1.0F / metal::sqrt(3.0F));
            const float middle = 0.5F * (sides.x + sides.y);
            const auto density = [&](const float t) { return (1.0F - arc.at(t).x) * arc.velocity(t).y; };
            return beside + metal::abs(half_width * (density(middle - node) + density(middle + node)));
        };
        const float own = span.x >= span.y || right() ? 0.0F : left() ? span.y - span.x : partial();
        return turn.y * own - (crossing < 1.0F ? turn.x * (1.0F - metal::saturate(crossing)) : 0.0F);
    }
};

// --- [WINDING]

struct Pixel_winding {
    float mean;
    uint unsettled;
    uint touching;
    uint inner_ends;
    uint directions;

    static auto initial(const int backdrop) -> Pixel_winding { return {float(backdrop), 0U, 0U, 0U, 0U}; }

    static auto read(const device uint* const words) -> Pixel_winding { return {as_type<float>(words[0]), words[1], words[2], words[3], words[4]}; }

    auto write(device uint* const words) const -> void {
        words[0] = as_type<uint>(mean);
        words[1] = unsettled;
        words[2] = touching;
        words[3] = inner_ends;
        words[4] = directions;
    }

    auto with(const Pixel_segment segment) const -> Pixel_winding {
        const bool touches = segment.touches();
        const float2 turn = segment.turn;
        const uint signs = uint(turn.x > 0.0F) | (uint(turn.x < 0.0F) << 1U) | (uint(turn.y > 0.0F) << 2U) | (uint(turn.y < 0.0F) << 3U);
        return {mean + segment.area(), unsettled + uint(!segment.settled()), touching + uint(touches), inner_ends + segment.inner_ends(), directions | (touches ? signs : 0U)};
    }

    auto divided_once() const -> bool { return touching <= 1U || (2U * touching - inner_ends <= 2U && directions != 0b1111U); }

    auto area(const vector_fill_rule rule) const -> float {
        constexpr float noise = 0x1p-16F;
        const float nearest = metal::rint(mean);
        const float settled = metal::abs(mean - nearest) <= noise ? nearest : mean;
        const float least = metal::floor(settled);
        const auto filled = [&](const int above) { return float(winding_filled(int(least) + above, rule)); };
        return rule == vector_fill_rule_disjoint ? metal::saturate(metal::abs(settled)) : metal::mix(filled(0), filled(1), settled - least);
    }
};

template <uint Depth>
struct Winding_counts {
    static constexpr constant uint limit = 1U << (Depth - 1U);

    metal::array<metal::array<uint4, Depth>, Pixel_samples::groups> planes;
    int base;

    auto add(const uint group, const uint4 members, const bool negative) -> void {
        const uint4 inverted(negative ? ~0U : 0U);
        fold(
            Steps<Depth>(),
            members,
            [&](const uint plane, const uint4 carry) {
                const uint4 held = planes[group][plane];
                planes[group][plane] = held ^ carry;
                return (held ^ inverted) & carry;
            },
            [](const uint4 carry) { return metal::any(carry != 0U); });
    }

    auto add(const Pixel_segment segment) -> void {
        const auto cut = [&] {
            const Quadratic_arc arc = segment.arc;
            const bool crossed = segment.crossing < 1.0F;
            each(Steps<Pixel_samples::groups>(), [&](const uint group) {
                const float4 y = Pixel_samples::down(group);
                const float4 x = Quadratic_arc::sampled(arc.parameters(1U, y), float4(arc.start.x), float4(arc.control.x), float4(arc.end.x)).position;
                const auto among = [](const bool4 held) { return metal::select(uint4(0U), uint4(~0U), held); };
                add(group, among(y >= segment.rows.x && y < segment.rows.y) & Pixel_samples::beyond(x, group), segment.turn.y < 0.0F);
                crossed ? add(group, among(y >= segment.crossing), segment.turn.x > 0.0F) : void();
            });
        };
        segment.settled() ? void(base += segment.whole()) : cut();
    }

    auto differing(const uint group, const int winding) const -> uint4 {
        const uint offset = uint(winding) - uint(base);
        const bool beyond = Depth < 32U && offset + limit >= 2U * limit;
        return fold(Steps<Depth>(), uint4(beyond ? ~0U : 0U), [&](const uint plane, const uint4 held) { return held | (planes[group][plane] ^ (((offset >> plane) & 1U) != 0U ? ~0U : 0U)); });
    }

    auto within(const int least) const -> bool {
        const uint4 outside = fold(Steps<Pixel_samples::groups>(), uint4(0U), [&](const uint group, const uint4 held) { return held | (differing(group, least) & differing(group, least + 1)); });
        return metal::all(outside == 0U);
    }

    auto filled(const vector_fill_rule rule) const -> Pixel_samples {
        const uint4 parity((base & 1) != 0 ? ~0U : 0U);
        return Pixel_samples::of([&](const uint group) { return rule == vector_fill_rule_even_odd ? planes[group][0] ^ parity : differing(group, 0); });
    }
};

// --- [OUTLINES]

struct Shape_outlines {
    static constexpr constant uint shallowest = 5U;
    static constexpr constant uint deepest = 8U;
    static constexpr constant uint dense_depth = 2U + uint(__builtin_ctz(vector_dense_window));

    constant vector_view& view;
    const device vector_shape* shapes;
    const device vector_placement* placements;
    const device vector_tile* tiles;
    const device vector_segment* segments;
    const device uint* areas;

    auto reference(const uint shape, const uint2 pixel) const -> vector_tile_reference { return {shape, outline_tile(placements[shape], pixel / view.tile_size)}; }

    auto stored(const vector_tile tile, const uint2 pixel) const -> size_t {
        const uint2 at = pixel % view.tile_size;
        return size_t(tile.dense) * view.tile_size * view.tile_size + (size_t(at.y) * view.tile_size + at.x) * coverage_planes(tile.count);
    }

    template <uint Most, typename State, typename Step>
    [[gnu::always_inline]] auto over_segments(const vector_tile tile, const State state, const Step step, const uint first = 0U) const -> State {
        const uint held = metal::min(tile.count, metal::subsat(view.segment_capacity, tile.first));
        return fold(Steps<Most>(metal::min(metal::subsat(held, first), Most)), state, [&](const uint index, const State before) { return step(segments[tile.first + first + index], before); });
    }

    template <uint Most, uint Depth>
    [[gnu::always_inline]] auto counted(const vector_tile tile, const float2 pixel) const -> Winding_counts<Depth> {
        Winding_counts<Depth> counts{{}, tile.backdrop};
        over_segments<Most>(tile, 0U, [&](const vector_segment segment, const uint) { return (counts.add(Pixel_segment(segment, pixel)), 0U); });
        return counts;
    }

    template <uint Most, uint Depth>
    [[gnu::noinline]] auto overlapped(const vector_tile tile, const Pixel_winding winding, const vector_fill_rule rule, const float2 pixel) const -> float {
        const auto counts = counted<Most, Depth>(tile, pixel);
        return counts.within(int(metal::floor(winding.mean))) ? winding.area(rule) : counts.filled(rule).area();
    }

    template <uint Most>
    auto winding(const vector_tile tile, const float2 pixel, const Pixel_winding before, const uint first = 0U) const -> Pixel_winding {
        return over_segments<Most>(tile, before, [&](const vector_segment segment, const Pixel_winding held) {
            return held.with(Pixel_segment(segment, pixel));
        }, first);
    }

    template <uint Most>
    auto exact_area(const vector_tile tile, const vector_fill_rule rule, const uint2 pixel) const -> float {
        const float2 origin = float2(pixel);
        const Pixel_winding held = winding<Most>(tile, origin, Pixel_winding::initial(tile.backdrop));
        const auto counted_overlap = [&] {
            if constexpr (Most < Winding_counts<deepest>::limit) {
                return overlapped<Most, deepest>(tile, held, rule, origin);
            } else {
                return held.unsettled < Winding_counts<deepest>::limit ? overlapped<Most, deepest>(tile, held, rule, origin) : overlapped<Most, dense_depth>(tile, held, rule, origin);
            }
        };
        return rule == vector_fill_rule_disjoint || held.divided_once() ? held.area(rule)
               : held.unsettled < Winding_counts<shallowest>::limit     ? overlapped<Most, shallowest>(tile, held, rule, origin)
                                                                        : counted_overlap();
    }

    [[gnu::noinline]] auto samples(const vector_tile_reference at, const uint2 pixel) const -> Pixel_samples {
        const vector_tile tile = tiles[at.tile];
        const vector_fill_rule rule = shapes[at.shape].fill_rule;
        const auto dense = [&] {
            return tile.count > vector_dense_window ? Pixel_samples::read(areas + stored(tile, pixel) + 1U)
                   : rule == vector_fill_rule_even_odd ? counted<vector_dense_window, 1U>(tile, float2(pixel)).filled(rule)
                                                       : counted<vector_dense_window, dense_depth>(tile, float2(pixel)).filled(rule);
        };
        const float2 origin = float2(pixel);
        const bool open = winding_filled(tile.backdrop, rule);
        return tile.count == 0U                                            ? (open ? Pixel_samples::whole() : Pixel_samples{})
               : tile.dense != vector_none                                 ? dense()
               : rule == vector_fill_rule_even_odd                         ? counted<vector_tile_segments, 1U>(tile, origin).filled(rule)
               : 2U * tile.count < uint(Winding_counts<shallowest>::limit) ? counted<vector_tile_segments, shallowest>(tile, origin).filled(rule)
                                                                           : counted<vector_tile_segments, deepest>(tile, origin).filled(rule);
    }

    auto area(const vector_tile_reference at, const uint2 pixel) const -> float {
        const vector_tile tile = tiles[at.tile];
        const vector_fill_rule rule = shapes[at.shape].fill_rule;
        return tile.count == 0U ? float(winding_filled(tile.backdrop, rule))
               : tile.dense != vector_none ? as_type<float>(areas[stored(tile, pixel)])
                                           : exact_area<vector_tile_segments>(tile, rule, pixel);
    }

    auto sample_chunk(const vector_tile tile, const vector_fill_rule rule, const float2 pixel, const uint row, const uint first, const int least, device int* const checkpoint) const -> uint2 {
        constexpr uint width = Pixel_samples::width;
        const float at = (float(row) + 0.5F) / float(Pixel_samples::height);
        metal::array<int, width> changes;
        each(Steps<width>(), [&](const uint column) { changes[column] = first > 0U ? checkpoint[column] : 0; });
        over_segments<vector_dense_segments>(
            tile,
            0U,
            [&](const vector_segment segment, const uint) {
                const Pixel_segment piece(segment, pixel);
                const auto crossing = [&] {
                    const float x = piece.arc.at(piece.arc.parameters(1U, float4(at)).x).x;
                    return Pixel_samples::begins(x, row);
                };
                const uint column = at >= piece.rows.x && at < piece.rows.y ? crossing() : width;
                column < width ? void(changes[column] += int(piece.turn.y)) : void();
                changes[0U] -= at >= piece.crossing ? int(piece.turn.x) : 0;
                return 0U;
            },
            first);
        const auto filled = [&] {
            struct Scan {
                int winding;
                uint2 samples;
            };
            return fold(Steps<width>(), Scan{tile.backdrop, uint2(0U)}, [&](const uint column, const Scan held) {
                const int winding = held.winding + changes[column];
                return Scan{winding, held.samples | uint2(uint(winding_filled(winding, rule)) << column, uint(winding) - uint(least) > 1U)};
            }).samples;
        };
        const auto saved = [&] {
            each(Steps<width>(), [&](const uint column) { checkpoint[column] = changes[column]; });
            return uint2(0U);
        };
        return tile.count - first <= vector_dense_segments ? filled() : saved();
    }
};

#endif
