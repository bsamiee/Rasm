#include <metal_stdlib>

#include "graphics/scheduling/ordering.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/ribbons.h"
#include "lines.h"
#include "sections.h"
#include "view.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint most_steadied = 16U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Drawn_part {
    float2 from;
    float2 to;
    float2 shares;
    float2 weights;
    uint count;

    [[gnu::always_inline]] static auto of(const viewport::View view, const device viewport_segment& segment, constant viewport_lines& lines) -> Drawn_part {
        const float3 start(segment.start);
        const float3 end(segment.end);
        const float3 first = (view.projection * float4(start, 1.0F)).xyw;
        const float3 last = (view.projection * float4(end, 1.0F)).xyw;
        const float2 wide = 1.0F + 2.0F * lines.margin / view.extent;
        const auto inside = [&](const float3 at) { return float4(at.z * wide - at.xy, at.z * wide + at.xy); };
        const float4 heads = inside(first);
        const float4 tails = inside(last);
        const float2 depths(view.distance(start) - view.near, view.distance(end) - view.near);
        const float4 crossings = heads / (heads - tails);
        const float4 enters = metal::select(float4(0.0F), crossings, heads < 0.0F);
        const float4 leaves = metal::select(float4(1.0F), crossings, tails < 0.0F);
        const float nearing = depths.x / (depths.x - depths.y);
        const float entry = metal::max(metal::max(enters.x, enters.y), metal::max3(enters.z, enters.w, depths.x < 0.0F ? nearing : 0.0F));
        const float exit = metal::min(metal::min(leaves.x, leaves.y), metal::min3(leaves.z, leaves.w, depths.y < 0.0F ? nearing : 1.0F));
        const bool seen = metal::all(metal::max(heads, tails) >= 0.0F) && metal::max(depths.x, depths.y) >= 0.0F && entry < exit;
        const auto clipped = [&]() -> Drawn_part {
            const auto pixel = [&](const float share) {
                const float3 at = metal::mix(first, last, share);
                return shading::ndc_to_pixel(at.xy / at.z, view.extent);
            };
            const float2 from = pixel(entry);
            const float2 to = pixel(exit);
            const float wanted = metal::clamp(metal::ceil(metal::distance(from, to) / lines.spacing), 1.0F, float(viewport_most_samples));
            return {from, to, float2(entry, exit), metal::mix(float2(first.z), float2(last.z), float2(entry, exit)), uint(wanted)};
        };
        return seen ? clipped() : Drawn_part{float2(0.0F), float2(0.0F), float2(0.0F), float2(1.0F), 1U};
    }

    auto seen() const -> bool { return shares.x < shares.y; }

    auto share(const uint place, const float within = 0.0F) const -> float {
        const float across = (float(place) + within) / float(count);
        const float weight = across * weights.x;
        return metal::mix(shares.x, shares.y, weight / (weights.y * (1.0F - across) + weight));
    }
};

struct Joint_places {
    uint stations;
    uint pieces;

    static auto of(const uint samples, const uint stations) -> Joint_places { return {stations, stations > 0U ? (samples + stations - 1U) / stations : 1U}; }

    auto piece_of(const uint place) const -> uint { return stations > 0U ? metal::min(place / stations, pieces - 1U) : 0U; }

    auto share(const thread Drawn_part& part, const uint joint) const -> float { return joint == 0U ? 0.0F : joint >= pieces ? 1.0F : part.share(joint * stations); }
};

struct Path_samples {
    uint first;
    uint count;
    bool closed;

    static auto of(const vector_contour chain, const device uint* const starts) -> Path_samples {
        const uint first = starts[chain.first_curve];
        return {first, starts[chain.first_curve + chain.curve_count] - first, chain.closed != 0U};
    }

    auto holds(const int place) const -> bool { return closed || (place >= 0 && place < int(count)); }

    auto at(const int place) const -> uint { return first + (closed ? uint(place + int(most_steadied * count)) % count : uint(metal::clamp(place, 0, int(count) - 1))); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto row_holding(const device uint* const starts, const uint rows, const uint index) -> uint {
    return partition_point(0U, rows, [&](const uint row) { return starts[row + 1U] <= index; });
}

static inline auto stroke_of(const viewport_pen pen, const viewport_line_state state) -> viewport_pen_stroke {
    switch (state) {
    case viewport_line_state_gone:
        return {viewport_none, viewport_none, viewport_none, 0U, 0U};
    case viewport_line_state_shown:
        return pen.visible;
    case viewport_line_state_hidden:
        return pen.hidden;
    case viewport_line_state_within:
        return pen.within;
    }
}

static inline auto cut_state(const uint object, const viewport_identity left, const viewport_identity under, const viewport_identity right) -> viewport_line_state {
    const bool touching = left.cut != 0U && right.cut != 0U && left.object != right.object;
    const bool alone = left.cut == 0U && right.cut == 0U;
    const bool drawn = touching ? object == metal::min(left.object, right.object) : alone || object == left.object || object == under.object || object == right.object;
    return !drawn ? viewport_line_state_gone : touching && left.material == right.material ? viewport_line_state_within : viewport_line_state_shown;
}

static inline auto station_values(const float distance, const viewport_line_sample sample, const float turn) -> packed_float4 {
    return packed_float4(distance, metal::max(sample.behind, 0.0F), metal::max(-sample.behind, 0.0F), turn);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SAMPLES]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_sample_counts(device uint* const counts [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant viewport_section& section [[buffer(3)]],
    constant viewport_lines& lines [[buffer(4)]],
    const uint row [[thread_position_in_grid]]) {
    row < count ? void(counts[row] = Drawn_part::of(viewport::View::from(section.camera), segments[row], lines).count) : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_samples(device viewport_line_sample* const samples [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    const device uint* const starts [[buffer(2)]],
    constant uint& rows [[buffer(3)]],
    constant uint& count [[buffer(4)]],
    constant viewport_section& section [[buffer(5)]],
    constant viewport_lines& lines [[buffer(6)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(0)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(1)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(2)]],
    const uint index [[thread_position_in_grid]]) {
    const auto taken = [&] {
        constexpr float farthest = 0x1p20F;
        const uint row = row_holding(starts, rows, index);
        const device viewport_segment& segment = segments[row];
        const viewport::View view = viewport::View::from(section.camera);
        const bool bare = metal::is_null_texture(positions) && metal::is_null_texture(depths);
        const Drawn_part part = Drawn_part::of(view, segment, lines);
        const uint place = index - starts[row];
        const float share = part.share(place, 0.5F);
        const float distance = view.distance(metal::mix(float3(segment.start), float3(segment.end), share));
        const float2 along = safe_normalize(part.to - part.from);
        const float2 across = metal::any(along != 0.0F) ? float2(-along.y, along.x) : float2(1.0F, 0.0F);
        const float2 middle = metal::mix(part.from, part.to, (float(place) + 0.5F) / float(part.count));
        const auto beside = [&](const float side) { return uint2(metal::clamp(metal::floor(middle + side * across), float2(0.0F), view.extent - 1.0F)); };
        const auto reached = [&] {
            const auto place = viewport::Surfaces{positions, {}, identities, depths, section.camera.depth}.placed(view);
            return metal::max(view.distance(place(int2(beside(-1.0F)))), view.distance(place(int2(beside(1.0F)))));
        };
        const auto named = [&](const float side) { return viewport_identity_unpacked(identities.read(beside(side)).xy); };
        const float behind = metal::min((bare ? INFINITY : reached()) - distance, farthest);
        const float4 kept(segment.kept);
        const bool left = part.seen() && ((share >= kept.x && share < kept.y) || (share >= kept.z && share < kept.w));
        const bool bounds = segment.kinds == viewport_line_flags_cut && !metal::is_null_texture(identities);
        const viewport_line_state seen = bounds ? cut_state(segment.object, named(-1.0F), named(0.0F), named(1.0F)) : viewport_line_state_shown;
        const bool hidden = behind < -(lines.bias * distance + segment.slack);
        const viewport_line_state state = !left ? viewport_line_state_gone : hidden ? viewport_line_state_hidden : seen;
        samples[index] = {distance, behind, state, uint(place == 0U && part.shares.x > 0.0F)};
    };
    index < count ? taken() : void();
}

// --- [JOINTS]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_joint_counts(device uint* const counts [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    const device uint* const starts [[buffer(2)]],
    const device vector_contour* const chains [[buffer(3)]],
    constant uint& sampled [[buffer(4)]],
    constant uint& count [[buffer(5)]],
    constant viewport_lines& lines [[buffer(6)]],
    const uint row [[thread_position_in_grid]]) {
    const auto counted = [&] {
        const vector_contour chain = chains[segments[row].chain];
        const bool ends = chain.closed == 0U && row + 1U == chain.first_curve + chain.curve_count;
        counts[row] = sampled > 0U ? Joint_places::of(starts[row + 1U] - starts[row], lines.stations).pieces + uint(ends) : 0U;
    };
    row < count ? counted() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_joint_rows(device vector_joint* const joints [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    const device uint* const starts [[buffer(2)]],
    const device uint* const firsts [[buffer(3)]],
    const device viewport_line_sample* const samples [[buffer(4)]],
    constant uint& rows [[buffer(5)]],
    constant uint& count [[buffer(6)]],
    constant viewport_section& section [[buffer(7)]],
    constant viewport_lines& lines [[buffer(8)]],
    const uint index [[thread_position_in_grid]]) {
    const auto placed = [&] {
        const uint row = row_holding(firsts, rows, index);
        const uint joint = index - firsts[row];
        const device viewport_segment& segment = segments[row];
        const viewport::View view = viewport::View::from(section.camera);
        const Drawn_part part = Drawn_part::of(view, segment, lines);
        const Joint_places places = Joint_places::of(part.count, lines.stations);
        const float3 point = metal::mix(float3(segment.start), float3(segment.end), places.share(part, joint));
        const uint nearest = joint >= places.pieces ? part.count - 1U : metal::min(joint * lines.stations, part.count - 1U);
        joints[index] = {point, 1.0F, station_values(view.distance(point), samples[starts[row] + nearest], segment.turn)};
    };
    index < count ? placed() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_paths(device vector_ribbon_path* const paths [[buffer(0)]],
    const device vector_contour* const chains [[buffer(1)]],
    const device uint* const firsts [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    const uint row [[thread_position_in_grid]]) {
    const auto stated = [&] {
        const vector_contour chain = chains[row];
        const uint first = firsts[chain.first_curve];
        paths[row] = {first, firsts[chain.first_curve + chain.curve_count] - first, chain.closed};
    };
    row < count ? stated() : void();
}

// --- [RUNS]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_states(device uint* const states [[buffer(0)]],
    device uint* const events [[buffer(1)]],
    device metal::atomic_uint* const parted [[buffer(2)]],
    const device viewport_line_sample* const samples [[buffer(3)]],
    const device viewport_segment* const segments [[buffer(4)]],
    const device uint* const starts [[buffer(5)]],
    const device vector_contour* const chains [[buffer(6)]],
    constant uint& rows [[buffer(7)]],
    constant uint& joined [[buffer(8)]],
    constant uint& count [[buffer(9)]],
    constant viewport_lines& lines [[buffer(10)]],
    constant viewport_pen* const pens [[buffer(11)]],
    const uint index [[thread_position_in_grid]]) {
    const auto read = [&] {
        const device viewport_segment& segment = segments[row_holding(starts, rows, index)];
        const viewport_pen pen = pens[segment.pen];
        const Path_samples path = Path_samples::of(chains[segment.chain], starts);
        const int place = int(index - path.first);
        const auto state = [&](const int at) {
            const viewport_line_state own = samples[path.at(at)].state;
            const auto steadied = [&] {
                const int reach = int(metal::min(lines.steadied, most_steadied));
                const uint3 choices(viewport_line_state_shown, viewport_line_state_hidden, viewport_line_state_within);
                const uint3 votes = fold(Steps<2U * most_steadied + 1U>(uint(2 * reach + 1)), uint3(0U), [&](const uint step, const uint3 held) {
                    return held + uint3(uint(samples[path.at(at + int(step) - reach)].state) == choices);
                });
                const uint most = metal::max3(votes.x, votes.y, votes.z);
                const uint voted = votes[uint(own) - 1U] == most ? uint(own) : choices[votes.x == most ? 0U : votes.y == most ? 1U : 2U];
                return stroke_of(pen, viewport_line_state(voted)).stroke != viewport_none ? voted : uint(viewport_line_state_gone);
            };
            return own != viewport_line_state_gone && path.holds(at) ? steadied() : uint(viewport_line_state_gone);
        };
        const auto entered = [&](const int at) { return samples[path.at(at)].entered != 0U; };
        const uint own = state(place);
        const bool starting = own != 0U && (own != state(place - 1) || entered(place));
        const bool ending = own != 0U && (own != state(place + 1) || entered(place + 1));
        states[index] = own;
        events[index] = joined > 0U ? uint(starting) + uint(ending) : 0U;
        starting || ending ? metal::atomic_store_explicit(&parted[segment.chain], 1U, metal::memory_order_relaxed) : void();
    };
    index < count ? read() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_rounds(device uint* const events [[buffer(0)]],
    const device uint* const parted [[buffer(1)]],
    const device uint* const states [[buffer(2)]],
    const device uint* const starts [[buffer(3)]],
    const device vector_contour* const chains [[buffer(4)]],
    constant uint& joined [[buffer(5)]],
    constant uint& count [[buffer(6)]],
    const uint row [[thread_position_in_grid]]) {
    const auto rounded = [&] {
        const uint first = starts[chains[row].first_curve];
        parted[row] == 0U && states[first] != 0U ? void(events[first] = 2U) : void();
    };
    joined > 0U && row < count ? rounded() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_ribbons(device vector_ribbon* const ribbons [[buffer(0)]],
    const device uint* const states [[buffer(1)]],
    const device uint* const events [[buffer(2)]],
    const device viewport_line_sample* const samples [[buffer(3)]],
    const device viewport_segment* const segments [[buffer(4)]],
    const device uint* const starts [[buffer(5)]],
    const device uint* const firsts [[buffer(6)]],
    const device vector_contour* const chains [[buffer(7)]],
    constant uint& rows [[buffer(8)]],
    constant uint& drawn [[buffer(9)]],
    constant uint& count [[buffer(10)]],
    constant viewport_section& section [[buffer(11)]],
    constant viewport_lines& lines [[buffer(12)]],
    constant viewport_pen* const pens [[buffer(13)]],
    const uint index [[thread_position_in_grid]]) {
    const uint before = events[index];
    const auto written = [&] {
        const uint row = row_holding(starts, rows, index);
        const device viewport_segment& segment = segments[row];
        const vector_contour chain = chains[segment.chain];
        const Path_samples path = Path_samples::of(chain, starts);
        const uint first_joint = firsts[chain.first_curve];
        const uint place = index - path.first;
        const uint first = events[path.first];
        const uint total = events[path.first + path.count] - first;
        const auto parts = [&](const uint one, const uint next) { return states[one] != states[next] || samples[next].entered != 0U; };
        const auto anchored = [&](const bool ending) -> vector_ribbon_end {
            const viewport::View view = viewport::View::from(section.camera);
            const Drawn_part part = Drawn_part::of(view, segment, lines);
            const Joint_places places = Joint_places::of(part.count, lines.stations);
            const uint sample = index - starts[row];
            const uint piece = places.piece_of(sample);
            const float4 kept(segment.kept);
            const float2 stretch = part.share(sample, 0.5F) < kept.y ? kept.xy : kept.zw;
            const float at = ending ? stretch.y < part.share(sample, 1.5F) ? metal::min(stretch.y, sample + 1U == part.count ? part.shares.y : 1.0F) : part.share(sample + 1U)
                             : stretch.x > part.share(sample, -0.5F) ? metal::max(stretch.x, sample == 0U ? part.shares.x : 0.0F)
                                                                     : part.share(sample);
            const float2 ends(places.share(part, piece), places.share(part, piece + 1U));
            const float distance = view.distance(metal::mix(float3(segment.start), float3(segment.end), at));
            return {firsts[row] - first_joint + piece, metal::saturate((at - ends.x) / (ends.y - ends.x)), station_values(distance, samples[index], segment.turn)};
        };
        const auto styled = [&](const uint ribbon) {
            const viewport_pen_stroke stroke = stroke_of(pens[segment.pen], viewport_line_state(states[index]));
            ribbons[ribbon].path = segment.chain;
            ribbons[ribbon].stroke = stroke.stroke;
            ribbons[ribbon].beneath = stroke.beneath;
            ribbons[ribbon].beneath_paint = stroke.beneath_paint;
            ribbons[ribbon].paint = stroke.paint + (segment.material < stroke.paints ? segment.material : 0U);
            ribbons[ribbon].identity = segment.object;
        };
        const uint pieces = firsts[chain.first_curve + chain.curve_count] - first_joint;
        const bool starting = parts(path.at(int(place) - 1), index) || (!path.closed && place == 0U);
        const bool ending = parts(index, path.at(int(place) + 1)) || (!path.closed && place + 1U == path.count);
        const auto whole = [&] {
            const uint ribbon = before / 2U;
            styled(ribbon);
            const packed_float4 values = anchored(false).values;
            ribbons[ribbon].start = {0U, 0.0F, values};
            ribbons[ribbon].end = {pieces - 1U, 1.0F, values};
        };
        const auto started = [&] {
            const uint ribbon = before / 2U;
            styled(ribbon);
            ribbons[ribbon].start = anchored(false);
        };
        const auto ended = [&] {
            const uint place_in_path = before + uint(starting) - first;
            const bool over_seam = path.closed && place_in_path == 0U;
            const uint ribbon = over_seam ? (first + total) / 2U - 1U : (first + place_in_path - uint(place_in_path % 2U == 0U)) / 2U;
            vector_ribbon_end end = anchored(true);
            end.piece += over_seam ? pieces : 0U;
            ribbons[ribbon].end = end;
        };
        !starting && !ending ? whole() : void();
        starting ? started() : void();
        ending ? ended() : void();
    };
    (index < count && drawn > 0U && events[index + 1U] > before) ? written() : void();
}

// --- [COUNTS]

[[kernel]] void viewport_line_totals(device viewport_line_counts& counts [[buffer(0)]],
    const device uint* const segment_starts [[buffer(1)]],
    const device uint* const sample_starts [[buffer(2)]],
    const device uint* const joint_starts [[buffer(3)]],
    const device uint* const events [[buffer(4)]],
    const device uint& chains [[buffer(5)]],
    const device uint& segments [[buffer(6)]],
    const device uint& samples [[buffer(7)]],
    const device uint& drawn [[buffer(8)]],
    constant uint& entries [[buffer(9)]]) {
    counts = {segment_starts[entries], chains, sample_starts[segments], joint_starts[segments], events[samples] / 2U, drawn};
}
