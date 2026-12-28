#pragma once

#ifdef __METAL_VERSION__

#include "drawings.h"
#include "drawings.hpp"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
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

    auto shared(const thread Pixel_samples& other) const -> Pixel_samples {
        return of([&](const uint group) { return rows[group] & other.rows[group]; });
    }

    auto without(const thread Pixel_samples& other) const -> Pixel_samples {
        return of([&](const uint group) { return rows[group] & ~other.rows[group]; });
    }

    auto row(const uint at) const -> uint { return rows[at / groups][at % groups]; }

    auto holds(const uint sample) const -> bool { return ((row(sample / width) >> (sample % width)) & 1U) != 0U; }

    auto first() const -> uint {
        return fold(
            Steps<height>(),
            uint(vector_none),
            [&](const uint at, const uint) { return row(at) != 0U ? at * width + metal::ctz(row(at)) : uint(vector_none); },
            [](const uint held) { return held == vector_none; });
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
        return rule == vector_fill_rule_nonoverlapping ? metal::saturate(metal::abs(settled)) : metal::mix(filled(0), filled(1), settled - least);
    }
};

struct Winding_counts {
    static constexpr constant uint capacity = metal::numeric_limits<uint>::digits - uint(__builtin_clz(vector_dense_window));

    metal::array<uint4, capacity> planes;
    uint4 base;
    uint depth;

    auto add(const Pixel_segment segment, const uint group, const float4 y) -> void {
        const auto cut = [&] {
            base -= metal::select(uint4(0U), uint4(uint(int(segment.turn.x))), y >= segment.crossing);
            const bool4 active = y >= segment.rows.x && y < segment.rows.y;
            const auto crossed = [&] {
                const Quadratic_arc arc = segment.arc;
                const float4 x = Quadratic_arc::sampled(arc.parameters(1U, y), float4(arc.start.x), float4(arc.control.x), float4(arc.end.x)).position;
                const uint4 members = metal::select(uint4(0U), Pixel_samples::beyond(x, group), active);
                const bool negative = segment.turn.y < 0.0F;
                base -= uint(negative);
                fold(
                    Steps<capacity>(depth),
                    negative ? ~members : members,
                    [&](const uint plane, const uint4 carry) {
                        const uint4 held = planes[plane];
                        planes[plane] = held ^ carry;
                        return held & carry;
                    },
                    [](const uint4 carry) { return metal::any(carry != 0U); });
            };
            metal::any(active) ? crossed() : void();
        };
        segment.settled() ? void(base += uint(segment.whole())) : cut();
    }

    auto differing(const int winding) const -> uint4 {
        const uint4 offset = uint(winding) - base;
        const uint4 beyond = metal::select(uint4(0U), uint4(~0U), (offset >> depth) != 0U);
        return fold(Steps<capacity>(depth), beyond, [&](const uint plane, const uint4 held) { return held | (planes[plane] ^ (0U - ((offset >> plane) & 1U))); });
    }

    auto filled(const vector_fill_rule rule) const -> uint4 { return rule == vector_fill_rule_evenodd ? planes[0U] ^ (0U - (base & 1U)) : differing(0); }
};

struct Sample_group {
    uint4 rows;
    bool outside;
};

// --- [OUTLINES]

struct Tile_outlines {
    constant vector_window& window;
    const device vector_tile* tiles;
    const device vector_segment* segments;
    const device uint* areas;

    static auto stored(const vector_tile tile, const uint2 pixel) -> size_t {
        const uint2 at = pixel % vector_tile_side;
        return size_t(tile.dense) * vector_tile_pixels + (size_t(at.y) * vector_tile_side + at.x) * area_words(tile.count);
    }

    template <uint Most, typename State, typename Step>
    [[gnu::always_inline]] auto over_segments(const vector_tile tile, const State state, const Step step, const uint first = 0U) const -> State {
        const uint held = metal::min(tile.count, metal::subsat(window.segments, tile.first));
        return fold(Steps<Most>(metal::min(metal::subsat(held, first), Most)), state, [&](const uint index, const State before) { return step(segments[tile.first + first + index], before); });
    }

    [[gnu::noinline]] auto counted(const vector_tile tile, const float2 pixel, const uint group, const vector_fill_rule rule, const thread Pixel_winding* const measured = nullptr) const
        -> Sample_group {
        const uint varying = measured != nullptr ? measured->unsettled : rule == vector_fill_rule_evenodd ? 1U : tile.count;
        const uint depth = metal::numeric_limits<uint>::digits - metal::clz(metal::max(varying, 1U));
        Winding_counts counts{{}, uint4(uint(tile.backdrop)), depth};
        const float4 y = Pixel_samples::down(group);
        const uint held = metal::min(tile.count, metal::subsat(window.segments, tile.first));
        each(Steps<vector_dense_window>(held), [&](const uint index) { counts.add(Pixel_segment(segments[tile.first + index], pixel), group, y); });
        const auto outside = [&] {
            const int least = int(metal::floor(measured->mean));
            return metal::any((counts.differing(least) & counts.differing(least + 1)) != 0U);
        };
        return {counts.filled(rule), measured != nullptr && outside()};
    }

    template <uint Most>
    auto winding(const vector_tile tile, const float2 pixel, const Pixel_winding before, const uint first = 0U) const -> Pixel_winding {
        return over_segments<Most>(tile, before, [&](const vector_segment segment, const Pixel_winding held) { return held.with(Pixel_segment(segment, pixel)); }, first);
    }

    template <uint Most>
    auto exact_area(const vector_tile tile, const vector_fill_rule rule, const uint2 pixel) const -> float {
        const float2 origin = float2(pixel);
        const Pixel_winding held = winding<Most>(tile, origin, Pixel_winding::initial(tile.backdrop));
        const auto overlapped = [&] {
            const uint2 totals = fold(Steps<Pixel_samples::groups>(), uint2(0U), [&](const uint group, const uint2 sum) {
                const Sample_group seen = counted(tile, origin, group, rule, &held);
                const uint4 hits = metal::popcount(seen.rows);
                return sum + uint2(hits.x + hits.y + hits.z + hits.w, uint(seen.outside));
            });
            return totals.y == 0U ? held.area(rule) : float(totals.x) / float(Pixel_samples::width * Pixel_samples::height);
        };
        return rule == vector_fill_rule_nonoverlapping || held.divided_once() ? held.area(rule) : overlapped();
    }

    [[gnu::noinline]] auto samples(const uint row, const vector_fill_rule rule, const uint2 pixel) const -> Pixel_samples {
        const vector_tile tile = tiles[row];
        return tile.count == 0U                   ? (winding_filled(tile.backdrop, rule) ? Pixel_samples::whole() : Pixel_samples{})
               : tile.count > vector_dense_window ? Pixel_samples::read(areas + stored(tile, pixel) + 1U)
                                                  : Pixel_samples::of([&](const uint group) { return counted(tile, float2(pixel), group, rule).rows; });
    }

    [[gnu::noinline]] auto area(const uint row, const vector_fill_rule rule, const uint2 pixel) const -> float {
        const vector_tile tile = tiles[row];
        return tile.count == 0U            ? float(winding_filled(tile.backdrop, rule))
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
