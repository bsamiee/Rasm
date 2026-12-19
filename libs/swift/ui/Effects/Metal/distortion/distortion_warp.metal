#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/warp.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/optics/warping.h"
#include "graphics/shading/color.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint sort_register_limit = 64U;

// --- [MODELS] --------------------------------------------------------------------------

struct Radix_buckets {
    uint4 c0;
    uint4 c1;
    uint4 c2;
    uint4 c3;
    int4 s0;
    int4 s1;
    int4 s2;
    int4 s3;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <metal_wrap_mode_code Across, metal_wrap_mode_code Down>
[[gnu::always_inline]] inline auto reframed(const Layer_site at, const float2 target, const float share, const float feather = 0.0F) -> half4 {
    const float2 extent = at.site.extent();
    const float2 from = at.site.position - at.site.bounds.xy;
    const float2 to = present(target) ? target - at.site.bounds.xy : from;
    const auto horizontal = [&] {
        const float move = to.x - from.x;
        return Across == metal_wrap_mode_code_periodic && share < 1.0F ? from.x + share * (move - extent.x * metal::rint(move / extent.x)) : metal::mix(from.x, to.x, share);
    };
    const auto wrapped = [](const metal_wrap_mode_code mode, const float coordinate, const float length) {
        return mode == metal_wrap_mode_code_clamp ? coordinate : folded(mode, coordinate, length, 0.0F).x;
    };
    const float2 position = float2(wrapped(Across, horizontal(), extent.x), wrapped(Down, metal::mix(from.y, to.y, share), extent.y));
    const float2 inset = metal::min(at.site.pixel * 0.5F, extent * 0.5F);
    const auto sample = [&](const float2 local) { return at.clamped(at.site.bounds.xy + metal::clamp(local, inset, extent - inset)); };
    const auto periodic = [&] {
        const float side = metal::min(position.x, extent.x - position.x);
        const float x = position.x < inset.x ? position.x : position.x - extent.x;
        return side < inset.x ? metal::mix(sample(float2(extent.x - inset.x, position.y)), sample(float2(inset.x, position.y)), half(0.5F + x / (2.0F * inset.x))) : sample(position);
    };
    return Across != metal_wrap_mode_code_periodic ? sample(position) : feather > 0.0F ? half4(polar_sample(position, extent.x, feather * share, sample)) : periodic();
}

template <metal_wrap_mode_code Across, metal_wrap_mode_code Down>
[[gnu::always_inline]] inline auto reframed(const Layer_site at, const float3 target, const float share) -> half4 {
    return reframed<Across, Down>(at, target.xy, share, target.z);
}

template <typename Field, metal_wrap_mode_code Across = metal_wrap_mode_code_mirror, metal_wrap_mode_code Down = metal_wrap_mode_code_mirror>
struct Mapped {
    Field field;

    auto moved(const Layer_site at, const float share) const -> half4 { return share == 0.0F ? at.center() : reframed<Across, Down>(at, field(at), share); }

    auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

template <typename Field, metal_wrap_mode_code Across, metal_wrap_mode_code Down>
[[gnu::always_inline]] inline auto drawn(const Mapped<Field, Across, Down> warp, const Layer_site at, const Blending_mode_code mode, const float share) -> half4 {
    return joined(at, warp.moved(at, share), mode, 1.0F);
}

static inline auto sort_metric_of(const half4 color, const metal_display_encoding encoding, const shader_sort_metric kind) -> float {
    const float4 linear = display_decoded_premultiplied(float4(color), encoding);
    const auto hsy = [&] {
        constexpr Grading_style_parameters style = {.saturation_scale = 1.4F, .style = grading_style_code_linear, .encoding = {}};
        return to_hsy(unpremultiply(linear).rgb, rec709_luma_weights, style);
    };
    switch (kind) {
    case shader_sort_metric_luma:
        return straight_luma(linear);
    case shader_sort_metric_hue:
        return hsy().x;
    case shader_sort_metric_saturation:
        return hsy().y;
    }
}

static inline auto sort_member_value(const half4 color, const metal_display_encoding encoding, const shader_pixel_sort record, const float line_shift) -> float {
    const auto measured = [&] {
        const float raw = sort_metric_of(color, encoding, record.metric);
        const float shifted = record.span == 0U && record.jitter > 0.0F ? (record.metric == shader_sort_metric_hue ? metal::fract(raw - line_shift) : raw - line_shift) : raw;
        const bool inside = record.low <= record.high ? shifted >= record.low && shifted <= record.high : shifted >= record.low || shifted <= record.high;
        return inside ? shifted : NAN;
    };
    return color.a > 0.0H ? measured() : NAN;
}

static inline auto sort_key_order(const float value, const float low, const float high, const bool descending) -> ulong {
    const float signed_value = descending ? -value : value;
    const uint bits = as_type<uint>(signed_value == 0.0F ? 0.0F : signed_value);
    const uint ordered = bits ^ (signed_value < 0.0F ? 0xFFFFFFFFU : 0x80000000U);
    const uint later = uint(low > high && ((value >= low) == descending));
    return (ulong(later) << 32U) | ulong(ordered);
}

static inline auto sort_segment_edge(const int index, const int line, const int count, const float jitter, const uint seed) -> int {
    const float phase = jitter > 0.0F ? (unit_draws(int4(index, line, 0, 0), seed).x - 0.5F) * jitter : 0.0F;
    return index * count + int(metal::round(phase * float(count)));
}

static inline auto sort_segment_of(const int index, const int line, const int count, const float jitter, const uint seed) -> int {
    const int bucket = index / count;
    const int low_edge = sort_segment_edge(bucket, line, count, jitter, seed);
    const int high_edge = sort_segment_edge(bucket + 1, line, count, jitter, seed);
    return index < low_edge ? bucket - 1 : index >= high_edge ? bucket + 1 : bucket;
}

// --- [WARP_FIELDS]

struct Heat_haze {
    shader_heat_haze record;

    auto operator()(const Layer_site at) const -> float2 {
        const float side = metal::min(at.site.extent().x, at.site.extent().y);
        const float2 origin = swiftui_rect_center(at.site.bounds);
        const float2 amount = varied(record.amplitude, at.place(), [&] { return at.center(); }) * float2(1.0F, record.vertical);
        const float2 point = (at.site.position - origin) / side;
        const float2 shifted = turbulent(point, record.source, record.seed, amount);
        const float2 reach = metal::abs(amount);
        return at.site.position + side * metal::clamp(shifted - point, -reach, reach);
    }
};

struct Lens_warp {
    shader_lens_warp record;

    auto operator()(const Site at) const -> float2 {
        const float radius = metal::fast::length(at.half_size());
        const float2 point = float2(record.center) + (at.centered() / radius) * float2(record.scale);
        const float2 bent = record.inverse != 0U ? undistorted(record.lens, point) : distorted(record.lens, point);
        return swiftui_rect_center(at.bounds) + bent * radius;
    }
};

struct Panorama {
    shader_panorama record;

    auto operator()(const Site at) const -> float2 {
        const float2 from = extent_of(record.output);
        const float2 into = extent_of(record.input);
        const float2 point = reprojected(record.output, window_of(record.output), record.input, window_of(record.input), record.turn, at.uv() * from);
        return at.bounds.xy + at.extent() * point / into;
    }
};

struct Planar {
    metal_packed_float4x4 homography;

    auto operator()(const Site at) const -> float2 {
        const float3 point = planar_point(transform(homography), at.uv());
        return at.bounds.xy + at.extent() * (point.z > 0.0F ? point.xy : at.uv());
    }
};

struct Edge_curl {
    shader_edge_curl record;

    auto operator()(const Site at) const -> float2 {
        const float down = at.uv().y;
        const auto [top, bottom] = 1.0F - metal::smoothstep(0.0F, record.band, float2(down, 1.0F - down));
        return at.position + float2(at.centered().x * record.pinch * (top + bottom), record.curl * (top - bottom));
    }
};

struct Liquify {
    shader_liquify record;

    auto operator()(const Site at) const -> float2 {
        return brushed(at.position, at.bounds.xy + at.extent() * record.center, record.travel, record.radius, record.pressure, record.turn, record.falloff);
    }
};

struct Mesh_warp {
    shader_mesh_warp record;

    auto operator()(const Site at) const -> float2 {
        const float2 radial = at.centered();
        const float radius = metal::min(at.extent().x, at.extent().y) * 0.5F;
        const float weight = metal::saturate(1.0F - metal::length_squared(radial / radius));
        return swiftui_rect_center(at.bounds) + rotation(weight * record.twist) * radial * (1.0F + weight * record.bulge) + at.extent() * record.offset;
    }
};

template <typename Field>
struct Centered {
    float2 origin;

    auto operator()(const Site at) const -> float2 {
        const float2 center = at.bounds.xy + at.extent() * origin;
        const float side = metal::min(at.extent().x, at.extent().y);
        return center + side * displaced((at.position - center) / side, *at.items<Field>());
    }
};

template <bool Inverse>
struct Polar {
    float3 record;

    auto operator()(const Site at) const -> float3 { return float3(at.bounds.xy + polar_point(at.position - at.bounds.xy, at.extent(), record.xy, Inverse), record.z); }
};

struct Shake {
    float time;

    auto operator()(const Site at) const -> float2 { return at.bounds.xy + shaken_point(at.position - at.bounds.xy, at.extent(), *at.items<Pose_shake_parameters>(), time); }
};

struct Displacement {
    shader_displacement record;

    auto operator()(const Layer_site at) const -> float2 {
        const auto height = [&](const float2 point) __attribute__((always_inline)) {
            const auto color = [&] { return at.clamped(point); };
            const Coverage_place place{at.site.bounds, point, at.site.pixel, at.site.encoding, at.site.image};
            return record.photographic != 0U ? straight_luma(at.site.linear(color())) : covered(record.map, place, color);
        };
        const float2 slope = relief_slope(height, at.site.position, record.radius) / 8.0F;
        return at.site.position + metal::clamp(slope, -1.0F, 1.0F) * record.strength;
    }
};

// --- [FINISHES]

struct Ripple {
    shader_ripple record;

    auto moved(const Layer_site at, const float share) const -> half4 {
        const float2 position = at.site.position - at.site.bounds.xy;
        const auto waved = [&](const shader_ripple_wave wave) {
            const float2 delta = position - wave.origin;
            const float lag = metal::fast::length(delta) - wave.speed * wave.elapsed;
            const float ring = metal::fast::exp(-metal::abs(lag) * wave.decay);
            const auto [crest, slope] = bearing(lag * wave.frequency);
            return ring * float3(safe_normalize(delta) * (wave.amplitude * slope), wave.crest * metal::max(crest, 0.0F));
        };
        const auto summed = [&](const auto& self, const float3 sum, const uint index) -> float3 { return index < record.count ? self(self, sum + waved(record.waves[index]), index + 1U) : sum; };
        const float3 ripple = summed(summed, float3(0.0F), 0U);
        const half4 color = reframed<metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp>(at, at.site.position - ripple.xy, share);
        return screen_surface(color, half3(half(share * ripple.z)));
    }

    auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

[[gnu::always_inline]] inline auto drawn(const Ripple ripple, const Layer_site at, const Blending_mode_code mode, const float share) -> half4 {
    return joined(at, share == 0.0F ? at.center() : ripple.moved(at, share), mode, 1.0F);
}

struct Emboss {
    shader_emboss record;

    auto operator()(const Layer_site at) const -> half4 {
        const auto relief = [&]() __attribute__((always_inline)) {
            const float2 shift = record.facing * record.radius;
            const float high = straight_luma(float4(at.clamped(at.site.position + shift)));
            const float low = straight_luma(float4(at.clamped(at.site.position - shift)));
            return record.strength * (high - low);
        };
        const float shading = record.radius > 0.0F && record.strength != 0.0F ? relief() : 0.0F;
        const half4 source = at.center();
        return shading != 0.0F || record.gray > 0.0F ? map_straight(source, [&](const half3 rgb) { return metal::saturate(metal::mix(float3(rgb), record.midpoint, record.gray) + shading); }) : source;
    }
};

struct Pixel_sort {
    shader_pixel_sort record;

    auto moved(const Layer_site at, const float share) const -> half4 {
        const float2 axis = record.vertical != 0U ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F);
        const float2 origin = (at.site.position - at.site.bounds.xy) / at.site.pixel;
        const int current = int(metal::floor(metal::dot(origin, axis)));
        const int line = int(metal::floor(metal::dot(origin, axis.yx)));
        const int extent = int(metal::ceil(metal::dot(at.site.extent(), axis) / at.site.pixel));
        const uint seed = seeded(record.seed);
        const float line_shift = record.span == 0U && record.jitter > 0.0F ? record.jitter * (2.0F * unit_draws(int4(0, line, 0, 0), seed).x - 1.0F) : 0.0F;
        const bool descending = record.descending != 0U;
        const auto metric = [&](const half4 color) __attribute__((always_inline)) { return sort_member_value(color, at.site.encoding, record, line_shift); };
        const half4 center = at.center();
        const float own = metric(center);
        const auto sorted = [&]() __attribute__((always_inline)) {
            const int count = int(record.span);
            const int segment = count > 0 ? sort_segment_of(current, line, count, record.jitter, seed) : 0;
            const int first = count > 0 ? metal::max(0, sort_segment_edge(segment, line, count, record.jitter, seed)) : 0;
            const int last = count > 0 ? metal::min(extent, sort_segment_edge(segment + 1, line, count, record.jitter, seed)) : extent;
            const auto sample = [&](const int index) __attribute__((always_inline)) { return at.tap(float(index - current) * at.site.pixel * axis); };
            const ulong own_key = sort_key_order(own, record.low, record.high, descending);

            const auto walk = [&](const auto& self, const int index, const int stop, const int step) -> int {
                return index != stop && metal::isfinite(metric(sample(index))) ? self(self, index + step, stop, step) : index - step;
            };
            const int low = walk(walk, current - 1, first - 1, -1);
            const int high = walk(walk, current + 1, last, 1);
            const int length = high - low + 1;
            const int rank = current - low;

            const auto select_small = [&]() -> int {
                metal::array<ulong, sort_register_limit> keys;
                const auto fill = [&](const auto& self, const int index) -> int {
                    const ulong ordered = index == current ? own_key : sort_key_order(metric(sample(index)), record.low, record.high, descending);
                    keys[uint(index - low)] = (ordered << 31U) | ulong(uint(index - low));
                    return index < high ? self(self, index + 1) : 0;
                };
                static_cast<void>(fill(fill, low));
                const auto forward = [&](const auto& scan, const int i, const int j0, const ulong pivot) -> int { return i <= j0 && keys[uint(i)] < pivot ? scan(scan, i + 1, j0, pivot) : i; };
                const auto backward = [&](const auto& scan, const int j, const int i0, const ulong pivot) -> int { return j >= i0 && keys[uint(j)] > pivot ? scan(scan, j - 1, i0, pivot) : j; };
                const auto partition = [&](const auto& split, const int i0, const int j0, const ulong pivot) -> int2 {
                    const int i = forward(forward, i0, j0, pivot);
                    const int j = backward(backward, j0, i0, pivot);
                    const uint slot_i = uint(metal::clamp(i, 0, length - 1));
                    const uint slot_j = uint(metal::clamp(j, 0, length - 1));
                    const ulong held_i = keys[slot_i];
                    const ulong held_j = keys[slot_j];
                    keys[slot_i] = i < j ? held_j : held_i;
                    keys[slot_j] = i < j ? held_i : held_j;
                    return i < j ? split(split, i + 1, j - 1, pivot) : i == j ? int2(i + 1, j - 1) : int2(i, j);
                };
                const auto select_rank = [&](const auto& self, const int lower, const int upper) -> ulong {
                    const int2 split = partition(partition, lower, upper, keys[uint(lower + (upper - lower) / 2)]);
                    const bool go_left = rank <= split.y && lower < split.y;
                    const bool go_right = !go_left && rank >= split.x && split.x < upper;
                    return go_left || go_right ? self(self, go_left ? lower : split.x, go_left ? split.y : upper) : keys[uint(rank)];
                };
                return low + int(select_rank(select_rank, 0, length - 1) & 0x7FFFFFFFUL);
            };

            const auto select_unbounded = [&]() -> int {
                const auto extrema = [&](const auto& self, const int index, const ulong2 range) -> ulong2 {
                    const ulong key = index == current ? own_key : sort_key_order(metric(sample(index)), record.low, record.high, descending);
                    const ulong2 next(metal::min(range.x, key), metal::max(range.y, key));
                    return index < high ? self(self, index + 1, next) : next;
                };
                const ulong2 bounds = extrema(extrema, low, ulong2(own_key, own_key));
                const ulong diff = bounds.x ^ bounds.y;
                const auto find_exact = [&](const ulong target, const uint tie_rank) -> int {
                    const auto scan = [&](const auto& self, const int index, const uint seen) -> int {
                        const ulong key = index == current ? own_key : sort_key_order(metric(sample(index)), record.low, record.high, descending);
                        const bool hit = key == target;
                        return hit && seen == tie_rank ? index : index < high ? self(self, index + 1, seen + uint(hit)) : current;
                    };
                    return scan(scan, low, 0U);
                };
                const auto pick = [](const Radix_buckets b, const uint remaining) __attribute__((always_inline)) -> uint4 {
                    const auto sum = [](const uint4 v) { return v.x + v.y + v.z + v.w; };
                    const uint4 quartets(sum(b.c0), sum(b.c1), sum(b.c2), sum(b.c3));
                    const uint4 before(0U, quartets.x, quartets.x + quartets.y, quartets.x + quartets.y + quartets.z);
                    const uint group = uint(remaining >= before.y) + uint(remaining >= before.z) + uint(remaining >= before.w);
                    const uint base = before[group];
                    const uint4 counts = group == 0U ? b.c0 : group == 1U ? b.c1 : group == 2U ? b.c2 : b.c3;
                    const int4 sites = group == 0U ? b.s0 : group == 1U ? b.s1 : group == 2U ? b.s2 : b.s3;
                    const uint4 preceding(0U, counts.x, counts.x + counts.y, counts.x + counts.y + counts.z);
                    const uint local = remaining - base;
                    const uint lane = uint(local >= preceding.y) + uint(local >= preceding.z) + uint(local >= preceding.w);
                    return uint4(group * 4U + lane, base + preceding[lane], counts[lane], uint(sites[lane]));
                };
                const auto tally = [&](const auto& step, const int index, const uint shift, const ulong prefix, const uint remaining, const Radix_buckets state) -> uint4 {
                    const ulong key = index == current ? own_key : sort_key_order(metric(sample(index)), record.low, record.high, descending);
                    const bool matched = (key >> (shift + 4U)) == prefix;
                    const uint bucket = uint((key >> shift) & 0xFULL);
                    const bool4 active(matched);
                    const uint4 slot(bucket);
                    const bool4 h0 = active && (uint4(0U, 1U, 2U, 3U) == slot);
                    const bool4 h1 = active && (uint4(4U, 5U, 6U, 7U) == slot);
                    const bool4 h2 = active && (uint4(8U, 9U, 10U, 11U) == slot);
                    const bool4 h3 = active && (uint4(12U, 13U, 14U, 15U) == slot);
                    const Radix_buckets next{
                        state.c0 + uint4(h0),
                        state.c1 + uint4(h1),
                        state.c2 + uint4(h2),
                        state.c3 + uint4(h3),
                        metal::select(state.s0, int4(index), h0),
                        metal::select(state.s1, int4(index), h1),
                        metal::select(state.s2, int4(index), h2),
                        metal::select(state.s3, int4(index), h3)
                    };
                    return index < high ? step(step, index + 1, shift, prefix, remaining, next) : pick(next, remaining);
                };
                const auto refine = [&](const auto& self, const uint shift, const ulong prefix, const uint remaining) -> int {
                    const Radix_buckets empty{uint4(0U), uint4(0U), uint4(0U), uint4(0U), int4(current), int4(current), int4(current), int4(current)};
                    const uint4 chosen = tally(tally, low, shift, prefix, remaining, empty);
                    const ulong next_prefix = (prefix << 4U) | ulong(chosen.x);
                    const uint next_remaining = remaining - chosen.y;
                    return chosen.z == 1U ? int(chosen.w) : shift == 0U ? find_exact(next_prefix, next_remaining) : self(self, shift - 4U, next_prefix, next_remaining);
                };
                const uint top = diff == 0ULL ? 0U : (63U - uint(metal::clz(diff))) & ~3U;
                return diff == 0ULL ? current : refine(refine, top, bounds.x >> (top + 4U), uint(rank));
            };

            const int chosen = length <= 1 ? current : uint(length) <= sort_register_limit ? select_small() : select_unbounded();
            return chosen == current ? center : at.tap(float(chosen - current) * (at.site.pixel * share) * axis);
        };
        return metal::isfinite(own) && (record.span == 0U || record.span > 1U) ? sorted() : center;
    }

    auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

[[gnu::always_inline]] inline auto drawn(const Pixel_sort sort, const Layer_site at, const Blending_mode_code mode, const float share) -> half4 {
    return joined(at, share == 0.0F ? at.center() : sort.moved(at, share), mode, 1.0F);
}

// --- [COMPUTE_SORT]

[[kernel, required_threads_per_threadgroup(32, 1, 1)]] void pixel_sort_keys(const metal::texture2d<half, metal::access::read> source [[texture(0)]],
    device uint2* const keys [[buffer(0)]],
    constant shader_effect_frame& frame [[buffer(1)]],
    constant shader_pixel_sort& record [[buffer(2)]],
    constant uint& padded_length [[buffer(3)]],
    const uint2 position [[thread_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint line = position.y;
    const bool vertical = record.vertical != 0U;
    const uint length = vertical ? source.get_height() : source.get_width();
    const uint seed = seeded(record.seed);
    const float line_shift = record.span == 0U && record.jitter > 0.0F ? record.jitter * (2.0F * unit_draws(int4(0, int(line), 0, 0), seed).x - 1.0F) : 0.0F;
    const bool descending = record.descending != 0U;
    const int count = int(record.span);
    const ulong row_base = ulong(line) * ulong(padded_length);

    const auto pack_chunk = [&](const auto& self, const uint base, const uint carry_span, const uint carry_member) -> uint {
        const uint index = base + lane;
        const bool active = index < length;
        const uint2 pixel = vertical ? uint2(line, index) : uint2(index, line);
        const float value = active ? sort_member_value(source.read(pixel), frame.encoding, record, line_shift) : NAN;
        const uint member = uint(count != 1 && metal::isfinite(value));
        const uint shifted_member = metal::simd_shuffle_up(member, 1U);
        const uint previous_member = lane == 0U ? carry_member : shifted_member;
        const bool cut =
            active && index > 0U && count > 1 && sort_segment_of(int(index), int(line), count, record.jitter, seed) != sort_segment_of(int(index) - 1, int(line), count, record.jitter, seed);
        const uint starts = index > 0U ? uint((member == 0U || previous_member == 0U) || cut) : 0U;
        const uint span_id = carry_span + metal::simd_prefix_inclusive_sum(starts);
        const auto encoded = [&] {
            const ulong key33 = member != 0U ? sort_key_order(value, record.low, record.high, descending) : 0ULL;
            const uint later = uint(key33 >> 32U);
            const uint ordered_desc = ~uint(key33);
            const uint ord31 = ordered_desc >> 1U;
            const uint phase_desc = 1U - later;
            const uint span_bits = 0xFFFFU - span_id;
            const uint key_x = (span_bits << 16U) | (phase_desc << 15U) | (ord31 >> 16U);
            const uint key_y = ~(((ord31 & 0xFFFFU) << 16U) | (0xFFFFU - index));
            return uint2(key_x, key_y);
        };
        keys[row_base + ulong(index)] = active ? encoded() : uint2(0U, 0xFFFFFFFFU);
        const uint next_base = base + 32U;
        return next_base < padded_length ? self(self, next_base, metal::simd_broadcast(span_id, 31U), metal::simd_broadcast(member, 31U)) : span_id;
    };
    static_cast<void>(pack_chunk(pack_chunk, 0U, 0U, 0U));
}

[[kernel]] void pixel_sort_gather(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    const device uint2* const keys [[buffer(0)]],
    constant shader_effect_frame& frame [[buffer(1)]],
    constant shader_pixel_sort& record [[buffer(2)]],
    constant shader_limit& limit [[buffer(3)]],
    constant uint& padded_length [[buffer(4)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const uint2 extent = uint2(output.get_width(), output.get_height());
    const Layer_site at = texture_layer_site(pixel, extent, source, {}, frame, nullptr, nullptr);
    const Limit_share share = share_of(at, limit, image);
    const auto moved = [&] {
        const bool vertical = record.vertical != 0U;
        const uint line = vertical ? pixel.x : pixel.y;
        const uint index = vertical ? pixel.y : pixel.x;
        const uint chosen = keys[ulong(line) * ulong(padded_length) + ulong(index)].y & 0xFFFFU;
        const float2 axis = vertical ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F);
        const half4 color = chosen == index ? at.center() : at.tap(float(int(chosen) - int(index)) * (frame.pixel * share.amount) * axis);
        return joined(at, color, share.mode, 1.0F);
    };
    output.write(share.amount > 0.0F ? moved() : at.center(), pixel);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#define INSTANTIATE_WARP(name, ...) \
    INSTANTIATE_EFFECT(name, layer_effect, __VA_ARGS__); \
    INSTANTIATE_KERNEL("image_" name, image_effect, __VA_ARGS__)

INSTANTIATE_WARP("heat_haze", Mapped<Heat_haze, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp>);
INSTANTIATE_WARP("lens_warp", Mapped<Lens_warp>);
INSTANTIATE_WARP("planar_warp", Mapped<Planar>);
INSTANTIATE_WARP("panorama_warp", Mapped<Panorama>);
INSTANTIATE_WARP("panorama_periodic", Mapped<Panorama, metal_wrap_mode_code_periodic, metal_wrap_mode_code_clamp>);
INSTANTIATE_WARP("edge_curl", Mapped<Edge_curl>);
INSTANTIATE_WARP("liquify", Mapped<Liquify>);
INSTANTIATE_WARP("mesh_warp", Mapped<Mesh_warp>);
INSTANTIATE_WARP("twirl_warp", Mapped<Centered<Twirl_parameters>>);
INSTANTIATE_WARP("bulge_warp", Mapped<Centered<Bulge_parameters>>);
INSTANTIATE_WARP("wave_warp", Mapped<Centered<Wave_parameters>>);
INSTANTIATE_WARP("kaleidoscope_warp", Mapped<Centered<Kaleidoscope_parameters>>);
INSTANTIATE_WARP("polar", Mapped<Polar<false>>);
INSTANTIATE_WARP("polar_inverse", Mapped<Polar<true>, metal_wrap_mode_code_periodic>);
INSTANTIATE_WARP("shake_warp", Mapped<Shake>);
INSTANTIATE_WARP("ripple", Ripple);
INSTANTIATE_WARP("displacement", Mapped<Displacement>);
INSTANTIATE_WARP("emboss", Emboss);
INSTANTIATE_WARP("pixel_sort", Pixel_sort);

#undef INSTANTIATE_WARP
