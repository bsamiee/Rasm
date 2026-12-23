#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/hash.h"
#include "graphics/vector/vector.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint vector_coverage_samples_per_axis [[function_constant(vector_coverage_samples_per_axis_index)]];
constant float vector_coverage_error_pixels [[function_constant(vector_coverage_error_pixels_index)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Vector_quad_vertex_out {
    float4 position [[position]];
    float2 sample_point;
    uint primitive_index [[flat]];
};

namespace {

struct Coverage_plane {
    float2 normal;
    float limit;

    auto partial() const -> bool { return metal::any(normal != 0.0F); }

    auto axial() const -> bool { return partial() && metal::any(normal == 0.0F); }

    auto admits(const Coverage_plane plane) const -> bool { return !partial() || metal::all(normal == plane.normal); }
};

struct Path_coverage {
    Quadratic_hit hit;
    Coverage_plane edge;
    bool inside;
    bool boundary;
    bool single;
    bool stroke_edge;
    bool subdivide;
};

struct Clip_sample {
    Coverage_plane plane;
    float opacity;
    bool subdivide;
};

struct Clip_coverage {
    float4 box;
    Coverage_plane first;
    Coverage_plane second;
    uint2 remaining;
    float opacity;
    bool empty;
    bool subdivide;

    auto open() const -> bool { return opacity > 0.0F && !empty && metal::all(box.xy < box.zw); }
};

struct Pixel_footprint {
    float2 center;
    float2 offset;
    float2 extent;

    auto half_extent() const -> float2 { return 0.5F * extent; }

    auto radius() const -> float { return metal::precise::length(half_extent()); }
};

struct Coverage_cell {
    uint2 address;
    uint side;

    auto next(const uint root) const -> Coverage_cell {
        const uint climb = metal::min(metal::ctz(~address.x), metal::ctz(~address.y));
        const uint stride = side << climb;
        const uint2 sibling = address >> climb;
        return {sibling ^ uint2(1U, sibling.x & 1U), stride < root ? stride : 0U};
    }
};

struct Pixel_coverage {
    float3 areas;
    bool subdivide;
};

struct Winding_interval {
    float end;
    int winding;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [HALF_PLANES]

auto full_plane(const bool inside) -> Coverage_plane { return {float2(0.0F), inside ? 1.0F : -1.0F}; }

auto pixel_plane(const float2 direction, const float limit) -> Coverage_plane {
#pragma METAL fp math_mode(safe)
    const auto cut = [&] {
        const float length = metal::precise::length(direction);
        return Coverage_plane{direction / length, limit / length};
    };
    return metal::abs(limit) < 0.5F * metal::dot(metal::abs(direction), float2(1.0F)) ? cut() : full_plane(limit >= 0.0F);
}

auto crop_box(const float4 box, const Coverage_plane plane) -> float4 {
    const float limit = plane.limit / metal::max(metal::abs(plane.normal.x), metal::abs(plane.normal.y));
    const float2 low = metal::select(box.xy, metal::max(box.xy, -limit), plane.normal < 0.0F);
    const float2 high = metal::select(box.zw, metal::min(box.zw, limit), plane.normal > 0.0F);
    return float4(low, high);
}

template <typename Geometry>
[[gnu::always_inline]] auto path_coverage(const Geometry& geometry, const device uint32_t* const points, const Pixel_footprint cell, const float error, const float radius, const bool fill)
    -> Path_coverage {
    const float reach = cell.radius();
    const auto sample = vector_field<true>(geometry, points, cell.center, radius + reach, fill, cell.offset, cell.half_extent() + radius);
    const bool inside = fill && vector_filled(sample.winding, geometry.fill_rule);
    const bool near = sample.support != Curve_support::distant;
    const float distance = metal::precise::sqrt(sample.squared);
    const bool fill_edge = fill && near && distance < reach;
    const bool stroke_edge = radius > 0.0F && near && metal::abs(distance - radius) < reach;
    const float2 tangent = sample.hit.tangent;
    const float2 left = float2(-tangent.y, tangent.x);
    const float side = -metal::dot(left, sample.hit.offset);
    const bool on_left = side == 0.0F ? (left.x != 0.0F ? left.x > 0.0F : left.y > 0.0F) : side > 0.0F;
    const int across = sample.winding + (on_left ? sample.hit.winding_step : -sample.hit.winding_step);
    const bool boundary = fill_edge && inside != vector_filled(across, geometry.fill_rule);
    const float2 normal = distance > 0.0F            ? (inside ? sample.hit.offset : -sample.hit.offset) / distance
                          : metal::any(left != 0.0F) ? metal::normalize(inside == on_left ? -left : left)
                                                     : float2(1.0F, 0.0F);
    const bool single = sample.support == Curve_support::single;
    const float bend = sample.curvature * reach * reach;
    const float offset_speed = metal::fma(-radius, sample.curvature, 1.0F);
    const bool fill_detail = fill_edge && (!single || (sample.hit.winding_step != 0 && (sample.hit.endpoint() || bend > 2.0F * error)));
    const bool stroke_detail = stroke_edge && (!single || (!sample.hit.linear && (sample.hit.endpoint() || offset_speed <= 0.0F || bend > 2.0F * error * offset_speed)));
    return {sample.hit, {normal, inside ? distance : -distance}, inside, boundary, single, stroke_edge, fill_detail || stroke_detail};
}

template <typename Sample>
[[gnu::always_inline]] auto clip_coverage(const uint count, const Sample sample) -> Clip_coverage {
    const Coverage_plane whole = full_plane(true);
    return fold(
        0U,
        count,
        1U,
        Clip_coverage{float4(float2(-0.5F), float2(0.5F)), whole, whole, uint2(count, 0U), 1.0F, false, false},
        [&](const uint index, const Clip_coverage held) {
            const auto current = sample(index);
            const auto plane = current.plane;
            const bool axial = plane.axial();
            const bool oblique = plane.partial() && !axial;
            const bool first = oblique && held.first.admits(plane);
            const bool second = oblique && !first && held.second.admits(plane);
            const bool extra = oblique && !first && !second;
            const auto tighter = [&](const Coverage_plane stored) { return stored.partial() && stored.limit <= plane.limit ? stored : plane; };
            const auto opposed = [&](const Coverage_plane stored) { return metal::all(stored.normal == -plane.normal) && stored.limit + plane.limit <= 0.0F; };
            const bool empty = held.empty || (!plane.partial() && plane.limit < 0.0F) || (oblique && (opposed(held.first) || opposed(held.second)));
            return Clip_coverage{
                axial ? crop_box(held.box, plane) : held.box,
                first ? tighter(held.first) : held.first,
                second ? tighter(held.second) : held.second,
                extra ? uint2(metal::min(held.remaining.x, index), index + 1U) : held.remaining,
                held.opacity * current.opacity,
                empty,
                held.subdivide || current.subdivide
            };
        },
        [](const Clip_coverage held) { return held.opacity > 0.0F && (held.open() || held.subdivide); });
}

// --- [AREAS]

auto pixel_areas(const float2 direction, const float3 limits) -> float3 {
    const float2 sides = metal::abs(direction);
    const float wider = metal::max(sides.x, sides.y);
    const float narrower = metal::min(sides.x, sides.y);
    const auto area = [&] {
        const float3 near = metal::max(0.5F * (wider + narrower) - metal::abs(limits), 0.0F);
        const float3 triangle = narrower > 0.0F ? 0.5F * (near / wider) * (near / narrower) : float3(0.0F);
        const float3 tail = metal::select((near - 0.5F * narrower) / wider, triangle, near < narrower);
        return metal::select(tail, 1.0F - tail, limits >= 0.0F);
    };
    return wider > 0.0F ? area() : float3(limits >= 0.0F);
}

template <typename Area, typename Plane, typename Integrate>
[[gnu::always_inline]] auto polygon_integral(const uint count, const Plane plane, const Area zero, const Integrate integrate) -> Area {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const uint total = count + 4U;
    const auto edge = [&](const uint index) {
        const float sign = (index & 1U) == 0U ? 1.0F : -1.0F;
        return index < 4U ? Coverage_plane{index < 2U ? float2(sign, 0.0F) : float2(0.0F, sign), 0.5F} : plane(index - 4U);
    };
    return fold(0U, total, 1U, zero, [&](const uint index, const Area area) {
        const auto line = edge(index);
        const auto contribution = [&] {
            const float2 tangent(-line.normal.y, line.normal.x);
            const float2 start = line.normal * line.limit;
            const float span_limit = 0.5F * metal::dot(metal::abs(tangent), float2(1.0F));
            const float2 interval = fold(
                0U,
                total,
                1U,
                float2(-span_limit, span_limit),
                [&](const uint slot, const float2 span) {
                    const auto intersect = [&] {
                        const auto bound = edge(slot);
                        const float slope = determinant(line.normal, bound.normal);
                        const bool same = metal::all(line.normal == bound.normal);
                        const bool opposite = metal::all(line.normal == -bound.normal);
                        const float gap = bound.limit - (same ? line.limit : opposite ? -line.limit : metal::dot(start, bound.normal));
                        const auto crossing = [&] {
                            const float cut = gap / slope;
                            return slope > 0.0F ? float2(span.x, metal::min(span.y, cut)) : float2(metal::max(span.x, cut), span.y);
                        };
                        const bool duplicate = slot < index && same && line.limit == bound.limit;
                        return slope != 0.0F ? crossing() : gap >= 0.0F && !duplicate ? span : float2(0.0F);
                    };
                    return slot == index ? span : intersect();
                },
                [](const float2 span) { return span.x < span.y; });
            return interval.x < interval.y ? integrate(line, tangent, interval) : zero;
        };
        return area + (line.partial() ? contribution() : zero);
    });
}

template <typename Plane>
[[gnu::always_inline]] auto clipped_areas(const uint count, const Plane plane, const float2 direction, const float3 limits) -> float4 {
#pragma METAL fp math_mode(safe)
    const float norm = metal::precise::length(direction);
    const float2 normal = norm > 0.0F ? direction / norm : float2(0.0F);
    const float reach = 0.5F * metal::dot(metal::abs(normal), float2(1.0F));
    const float3 cuts = norm > 0.0F ? metal::clamp(limits / norm, -reach, reach) : float3(0.0F);
    const float4 areas = polygon_integral(count, plane, float4(0.0F), [&](const Coverage_plane line, const float2 tangent, const float2 interval) {
        const float2 projection = metal::fma(metal::dot(normal, tangent), interval, metal::dot(normal, line.normal * line.limit));
        const float low = metal::min(projection.x, projection.y);
        const float high = metal::max(projection.x, projection.y);
        const float3 deficit = metal::max(cuts - low, 0.0F);
        const float3 tail = metal::max(cuts - high, 0.0F);
        const float3 divisor = metal::max(deficit, high - low);
        const float3 fraction = deficit / metal::select(divisor, float3(1.0F), divisor == 0.0F);
        return (interval.y - interval.x) * float4(0.5F * line.limit, -0.5F * metal::dot(normal, line.normal) * (deficit + tail) * fraction);
    });
    const float whole = metal::saturate(areas.x);
    return float4(whole, norm > 0.0F ? metal::clamp(areas.yzw, 0.0F, whole) : whole * float3(limits >= 0.0F));
}

auto disc_flux(const float2 from, const float2 to, const float radius) -> float {
#pragma METAL fp math_mode(safe)
    const float2 edge = to - from;
    const float length = metal::precise::length(edge);
    const auto arc = [&](const float2 a, const float2 b) { return radius * radius * metal::precise::atan2(determinant(a, b), metal::dot(a, b)); };
    const auto flux = [&] {
        const float2 direction = edge / length;
        const float height = determinant(from, direction);
        const auto chord = [&] {
            const float half_chord = metal::precise::sqrt((radius - metal::abs(height)) * (radius + metal::abs(height)));
            const float2 span = metal::clamp(float2(-half_chord, half_chord) - metal::dot(from, direction), 0.0F, length);
            const float entry = span.x > 0.0F ? arc(from, metal::fma(direction, float2(span.x), from)) : 0.0F;
            const float exit = span.y < length ? arc(metal::fma(direction, float2(span.y - length), to), to) : 0.0F;
            return span.x < span.y ? entry + height * (span.y - span.x) + exit : arc(from, to);
        };
        return metal::abs(height) < radius ? chord() : arc(from, to);
    };
    return length > 0.0F ? 0.5F * flux() : 0.0F;
}

template <typename Plane>
[[gnu::always_inline]] auto capsule_area(const Quadratic_hit hit, const float radius, const float2 footprint, const float2 offset, const uint count, const Plane plane) -> float {
#pragma METAL fp math_mode(safe)
    const float length = metal::precise::length(hit.tangent);
    const float2 direction = length > 0.0F ? hit.tangent / length : float2(1.0F, 0.0F);
    const float2 normal(-direction.y, direction.x);
    const float2 origin = metal::fma(hit.tangent, float2(hit.parameter), offset - hit.offset);
    const auto slab = [&](const float2 a, const float2 b, const float advance) {
        const float2 across(metal::dot(normal, a), metal::dot(normal, b));
        const float low = metal::min(across.x, across.y);
        const float high = metal::max(across.x, across.y);
        const float2 clipped = metal::clamp(float2(low, high), -radius, radius);
        const float span = high - low;
        const float plateau = metal::max(high - radius, 0.0F) - metal::max(-radius - low, 0.0F);
        const float middle = 0.5F * (clipped.x + clipped.y) * (clipped.y - clipped.x);
        const float mean = low >= radius || high <= -radius || span == 0.0F ? clipped.x : (middle + radius * plateau) / span;
        return -advance * mean;
    };
    const float area = polygon_integral(count, plane, 0.0F, [&](const Coverage_plane line, const float2 tangent, const float2 interval) {
        const float2 start = footprint * (line.normal * line.limit) + origin;
        const float2 delta = footprint * tangent;
        const float2 from = metal::fma(delta, float2(interval.x), start);
        const float2 to = metal::fma(delta, float2(interval.y), start);
        const auto segment = [&] {
            const float along = metal::dot(direction, from);
            const float advance = metal::dot(direction, to - from);
            const float2 cuts = advance != 0.0F ? metal::saturate((float2(0.0F, length) - along) / advance) : float2(float(along < 0.0F), float(along <= length));
            const float2 span = advance >= 0.0F ? cuts : cuts.yx;
            const float2 a = metal::mix(from, to, span.x);
            const float2 b = metal::mix(from, to, span.y);
            const float2 first = advance < 0.0F ? hit.tangent : float2(0.0F);
            const float2 second = hit.tangent - first;
            return disc_flux(from - first, a - first, radius) + slab(a, b, advance * (span.y - span.x)) + disc_flux(b - second, to - second, radius);
        };
        return length > 0.0F ? segment() : disc_flux(from, to, radius);
    });
    return metal::saturate(area / (footprint.x * footprint.y));
}

template <typename Geometry>
[[gnu::always_inline]] auto winding_interval(const Geometry& shape, const device uint32_t* const points, const Pixel_footprint cell, const float y, const float2 interval) -> Winding_interval {
#pragma METAL fp math_mode(safe)
    const auto curve_at = vector_quadratics(shape, points, cell.center, cell.offset + float2(0.0F, y));
    return fold(0U, shape.quad_count, 1U, Winding_interval{interval.y, 0}, [&](const uint index, const Winding_interval held) {
        const auto curve = curve_at(index);
        const float2 low = metal::min3(curve.start, curve.control, curve.end);
        const float2 high = metal::max3(curve.start, curve.control, curve.end);
        const auto intersect = [&] {
            const auto local = [&] {
                const auto ray = quadratic_ray(curve);
                const float2 positions = ray.positions / ray.divisor;
                const bool2 crosses = positions > interval.x;
                const float2 next = metal::select(float2(held.end), metal::min(positions, held.end), crosses);
                return Winding_interval{metal::min(next.x, next.y), held.winding + int(crosses.x) - int(crosses.y)};
            };
            return low.x >= held.end ? Winding_interval{held.end, held.winding + int(curve.start.y > 0.0F) - int(curve.end.y > 0.0F)} : local();
        };
        return high.x > interval.x && low.y <= 0.0F && high.y > 0.0F ? intersect() : held;
    });
}

[[gnu::noinline]] auto winding_area(
    const device vector_primitive& path, const vector_clip_span span, const device vector_clip* const clips, const device uint32_t* const points, const Pixel_footprint cell) -> float {
    const auto intersect = [&](const float4 box, const float4 bounds) {
        const float2 origin = (bounds.xy - cell.center) - cell.offset;
        return float4(metal::max(origin, box.xy), metal::min(origin + bounds.zw, box.zw));
    };
    const auto clip_at = [&](const uint index) -> const device vector_clip& { return clips[size_t(span.offset) + index]; };

    struct Scan_bounds {
        float4 box;
        uint curves;
    };

    const auto domain = fold(0U, span.count, 1U, Scan_bounds{intersect(float4(-cell.half_extent(), cell.half_extent()), path.bounds), path.quad_count}, [&](const uint index, const Scan_bounds held) {
        const device vector_clip& clip = clip_at(index);
        return Scan_bounds{intersect(held.box, clip.bounds), metal::addsat(held.curves, clip.quad_count)};
    });
    const auto box = domain.box;
    const auto area = [&] {
        const uint intervals = metal::addsat(metal::addsat(domain.curves, domain.curves), 1U);
        const auto horizontal = [&](const float y) {
            struct Interior_interval {
                float end;
                bool inside;
            };
            return fold(
                0U,
                intervals,
                1U,
                float2(box.x, 0.0F),
                [&](const uint, const float2 held) {
                    const auto segment = winding_interval(path, points, cell, y, float2(held.x, box.z));
                    const auto occupied = fold(
                        0U,
                        span.count,
                        1U,
                        Interior_interval{segment.end, vector_filled(segment.winding, path.fill_rule)},
                        [&](const uint index, const Interior_interval active) {
                            const device vector_clip& clip = clip_at(index);
                            const auto clip_segment = winding_interval(clip, points, cell, y, float2(held.x, active.end));
                            return Interior_interval{clip_segment.end, vector_filled(clip_segment.winding, clip.fill_rule)};
                        },
                        [](const Interior_interval active) { return active.inside; });
                    return float2(occupied.end, held.y + (occupied.inside ? occupied.end - held.x : 0.0F));
                },
                [&](const float2 held) { return held.x < box.z; })
                .y;
        };
        const float height = box.w - box.y;
        const float center = box.y + 0.5F * height;
        const float node = 0.5F * height * metal::precise::rsqrt(3.0F);
        return (horizontal(center - node) + horizontal(center + node)) * (0.5F * height / cell.extent.x / cell.extent.y);
    };
    return metal::all(box.xy < box.zw) ? area() : 0.0F;
}

template <typename Clip>
[[gnu::always_inline]] auto covered_areas(const Path_coverage path, const Clip_coverage mask, const Clip clip, const Pixel_footprint cell, const float radius, const bool fill) -> float3 {
    const float2 size = mask.box.zw - mask.box.xy;
    const float2 center = 0.5F * (mask.box.xy + mask.box.zw);
    const float2 direction = cell.extent * path.edge.normal;
    const float shift = path.edge.limit - metal::dot(direction, center);
    const float support = 0.5F * metal::dot(metal::abs(direction * size), float2(1.0F));
    const bool round = path.hit.endpoint();
    const float3 limits(shift, round && path.inside ? support : shift + radius, round && !path.inside ? -support : shift - radius);
    const uint known = uint(mask.first.partial()) + uint(mask.second.partial());
    const uint count = known + metal::subsat(mask.remaining.y, mask.remaining.x);
    const auto cropped = [&](const uint index) {
        const auto plane = index == 0U ? mask.first : index < known ? mask.second : clip(mask.remaining.x + index - known).plane;
        const bool redundant = index >= known && (plane.axial() || mask.first.admits(plane) || mask.second.admits(plane));
        return redundant ? full_plane(true) : pixel_plane(plane.normal * size, plane.limit - metal::dot(plane.normal, center));
    };
    const float extent = size.x * size.y;
    const float2 footprint = cell.extent * size;
    const float2 origin = cell.extent * center;
    const auto capped = [&] {
        const float length = metal::precise::length(path.hit.tangent);
        const auto touches_end = [&] {
            const float2 tangent = path.hit.tangent / length;
            const float span = 0.5F * metal::dot(metal::abs(footprint * tangent), float2(1.0F));
            const float2 ends = metal::fma(float2(-path.hit.parameter, 1.0F - path.hit.parameter), float2(length), float2(metal::dot(tangent, path.hit.offset - origin)));
            return ends.x > -span || ends.y < span;
        };
        return metal::all(footprint > 0.0F) && (length == 0.0F || touches_end());
    };
    const bool exact = path.stroke_edge && path.single && path.hit.linear && capped();
    const auto plane_areas = [&] { return count > 0U ? clipped_areas(count, cropped, direction * size, limits) : float4(1.0F, pixel_areas(direction * size, limits)); };
    const float4 area = exact && !path.boundary && !path.inside ? float4(0.0F) : plane_areas();
    const float body = !fill ? 0.0F : path.boundary ? area.y : path.inside ? area.x : 0.0F;
    const auto capsule = [&] {
        const float line = capsule_area(path.hit, radius, footprint, origin, count, cropped);
        const auto overlap = [&] {
            const auto edge = pixel_plane(direction * size, shift);
            const auto clipped = [&](const uint index) { return index == count ? edge : cropped(index); };
            return edge.partial() ? capsule_area(path.hit, radius, footprint, origin, count + 1U, clipped) : edge.limit >= 0.0F ? line : 0.0F;
        };
        const float shared = path.boundary ? overlap() : path.inside ? line : 0.0F;
        return float2(line, metal::min(shared, body));
    };
    const auto strip = [&] {
        const float line = metal::max(area.z - area.w, 0.0F);
        const float shared = path.boundary ? metal::clamp(area.y - area.w, 0.0F, line) : path.inside ? line : 0.0F;
        return float2(line, shared);
    };
    return (mask.opacity * extent) * float3(body, radius > 0.0F ? exact ? capsule() : strip() : float2(0.0F));
}

// --- [PIXELS]

template <typename Sample>
[[gnu::always_inline]] auto integrate_pixel(const Pixel_footprint pixel, const Sample sample) -> float3 {
    constexpr uint bits = metal::numeric_limits<uint>::digits;
    const uint requested = is_function_constant_defined(vector_coverage_samples_per_axis) ? vector_coverage_samples_per_axis : uint(vector_coverage_default_samples_per_axis);
    const uint side = metal::clamp(requested, 1U, uint(vector_coverage_max_samples_per_axis));
    const float inverse = 1.0F / float(side);
    const float error =
        is_function_constant_defined(vector_coverage_error_pixels) ? metal::max(vector_coverage_error_pixels, 0.0F) * metal::min(pixel.extent.x, pixel.extent.y) : pixel.radius() * inverse;
    const auto root = sample(pixel, side > 1U, error);
    const auto refine = [&] {
        const uint root_side = 1U << (bits - metal::clz(side - 1U));
        struct Integral {
            Coverage_cell cell;
            float3 area;
        };
        const auto step = [&](const uint, const Integral held) {
            const auto cell = held.cell;
            const uint2 first = cell.address * cell.side;
            const uint2 last = metal::min(first + cell.side, side);
            const auto evaluate = [&] {
                const float2 size = float2(last - first) * inverse;
                const float2 center = float2(int2(first) + int2(last) - int(side)) * (0.5F * inverse);
                const Pixel_footprint footprint{pixel.center, pixel.offset + pixel.extent * center, pixel.extent * size};
                const auto area = sample(footprint, cell.side > 1U, error);
                return Pixel_coverage{area.areas * size.x * size.y, area.subdivide};
            };
            const auto area = metal::all(first < last) ? evaluate() : Pixel_coverage{float3(0.0F), false};
            const auto next = area.subdivide ? Coverage_cell{cell.address * 2U, cell.side / 2U} : cell.next(root_side);
            return Integral{next, held.area + area.areas};
        };
        const auto has_cell = [](const Integral held) { return held.cell.side != 0U; };
        const uint per_batch = root_side + (root_side + 2U) / 3U;
        return fold(
            0U, root_side, 1U, Integral{{uint2(0U), root_side / 2U}, float3(0.0F)}, [&](const uint, const Integral held) { return fold(0U, per_batch, 1U, held, step, has_cell); }, has_cell)
            .area;
    };
    const float3 area = root.subdivide ? refine() : root.areas;
    const float2 painted = metal::saturate(area.xy);
    return float3(painted, metal::clamp(area.z, 0.0F, metal::min(painted.x, painted.y)));
}

template <bool TestBounds>
[[gnu::always_inline]] auto vector_layering(
    const device vector_primitive* const primitives, const device uint32_t* const points, const device vector_clip_span* const clip_spans, const device vector_clip* const clips) {
    return [=](const float4 backdrop, const uint index, const uint2 position, const Pixel_footprint footprint) __attribute__((always_inline)) {
        const device vector_primitive& primitive = primitives[index];
        const bool fill = primitive.fill_color.a > 0.0F;
        const float radius = primitive.stroke_color.a > 0.0F ? vector_stroke_radius(primitive.stroke_width) : 0.0F;
        const bool visible = primitive.quad_count != 0U && (fill || radius > 0.0F) && (!TestBounds || vector_bounds_overlap(primitive.bounds, footprint.center, footprint.half_extent() + radius));
        const auto shade = [&] {
            const auto span = clip_spans[index];
            const auto sample = [&](const Pixel_footprint cell, const bool refine, const float error) __attribute__((always_inline)) -> Pixel_coverage {
                const auto clip = [&](const uint slot) __attribute__((always_inline)) {
                    const device vector_clip& mask = clips[size_t(span.offset) + slot];
                    const auto geometry = [&] {
                        const auto path = path_coverage(mask, points, cell, error, 0.0F, true);
                        const auto plane = path.boundary ? pixel_plane(cell.extent * path.edge.normal, path.edge.limit) : full_plane(path.inside);
                        const float opacity = path.subdivide || plane.partial() || plane.limit >= 0.0F ? metal::saturate(mask.opacity) : 0.0F;
                        return Clip_sample{plane, opacity, path.subdivide};
                    };
                    return vector_clip_overlaps(mask, cell.center, cell.half_extent(), cell.offset) ? geometry() : Clip_sample{full_plane(false), 0.0F, false};
                };
                const auto mask = clip_coverage(span.count, clip);
                const auto paint = [&] {
                    const auto path = path_coverage(primitive, points, cell, error, radius, fill);
                    const bool detail = path.subdivide || mask.subdivide;
                    const bool split = refine && path.subdivide;
                    const auto resolve = [&] {
                        return detail && radius == 0.0F ? float3(mask.opacity * winding_area(primitive, span, clips, points, cell), float2(0.0F))
                               : mask.open()            ? covered_areas(path, mask, clip, cell, radius, fill)
                                                        : float3(0.0F);
                    };
                    return Pixel_coverage{split ? float3(0.0F) : resolve(), split};
                };
                const bool split_clip = refine && mask.subdivide;
                return mask.opacity > 0.0F && (mask.open() || mask.subdivide) && !split_clip ? paint() : Pixel_coverage{float3(0.0F), mask.opacity > 0.0F && split_clip};
            };
            const float3 area = integrate_pixel(footprint, sample);
            const auto paint = [&] {
                const auto mode = static_cast<Blending_mode_code>(primitive.blend_mode);
                const bool dissolve = mode == blending_mode_code_dissolve;
                const float4 under = dissolve ? float4(0.0F) : backdrop;
                const auto ink = [&](const float4 tint, const metal_table_texture image) {
                    const float4 solid = premultiply(tint);
                    return metal::is_null_texture(image) ? solid : solid * image.read(position);
                };
                const float4 body = area.x > 0.0F ? blend_premultiplied(under, ink(primitive.fill_color, primitive.fill_image), mode) : under;
                const float4 stroke = area.y > 0.0F ? ink(primitive.stroke_color, primitive.stroke_image) : float4(0.0F);
                const float4 line = area.y > area.z ? blend_premultiplied(under, stroke, mode) : under;
                const float4 both = area.z > 0.0F ? blend_premultiplied(body, stroke, mode) : body;
                const float4 painted = metal::mix(under, body, area.x) + (line - under) * (area.y - area.z) + (both - body) * area.z;
                return dissolve ? (unit_draws(pcg(uint3(position, index))).x < painted.a ? float4(unpremultiply(painted).rgb, 1.0F) : backdrop) : painted;
            };
            return metal::any(area.xy > 0.0F) ? paint() : backdrop;
        };
        return visible ? shade() : backdrop;
    };
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto vector_quad_vertex(
    const uint vertex_id [[vertex_id]], const uint instance_id [[instance_id]], constant vector_tile_uniforms& uniforms [[buffer(0)]], const device vector_primitive* const primitives [[buffer(1)]])
    -> Vector_quad_vertex_out {
    const device vector_primitive& primitive = primitives[instance_id];
    const float4 bounds = vector_padded_bounds(primitive.bounds, primitive.stroke_width);
    const float2 pixel = metal::select(bounds.xy, bounds.zw, bool2((uint2(vertex_id) >> uint2(0U, 1U)) & 1U));
    const float2 ndc = metal::fma(pixel / float2(uniforms.viewport_width, uniforms.viewport_height), float2(2.0F, -2.0F), float2(-1.0F, 1.0F));
    return {float4(ndc, 0.0F, 1.0F), pixel, instance_id};
}

[[fragment]] auto vector_resolve_fragment(const Vector_quad_vertex_out in [[stage_in]],
    const float4 backdrop [[color(0)]],
    const device vector_primitive* const primitives [[buffer(1)]],
    const device uint32_t* const points [[buffer(2)]],
    const device vector_clip_span* const clip_spans [[buffer(5)]],
    const device vector_clip* const clips [[buffer(6)]]) -> float4 {
    const Pixel_footprint footprint{in.sample_point, float2(0.0F), metal::abs(float2(metal::dfdx(in.sample_point.x), metal::dfdy(in.sample_point.y)))};
    return vector_layering<false>(primitives, points, clip_spans, clips)(backdrop, in.primitive_index, uint2(in.position.xy), footprint);
}

[[kernel]] void vector_resolve_compute(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant vector_tile_uniforms& uniforms [[buffer(0)]],
    const device vector_primitive* const primitives [[buffer(1)]],
    const device uint32_t* const points [[buffer(2)]],
    const device vector_tile_bin* const bins [[buffer(3)]],
    const device uint* const indices [[buffer(4)]],
    const device vector_clip_span* const clip_spans [[buffer(5)]],
    const device vector_clip* const clips [[buffer(6)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float4 background = premultiply(uniforms.background_color);
    const auto resolve = [&] {
        const uint2 tile = gid / uniforms.tile_size;
        const vector_tile_bin bin = bins[size_t(tile.y) * vector_tile_grid(uniforms).x + tile.x];
        const Pixel_footprint footprint{shading::sample_position(gid), float2(0.0F), float2(1.0F)};
        const auto layered = vector_layering<true>(primitives, points, clip_spans, clips);
        return fold(0U, bin.count, 1U, background, [&](const uint slot, const float4 backdrop) { return layered(backdrop, indices[bin.offset + slot], gid, footprint); });
    };
    const bool inside = uniforms.tile_size != 0U && metal::all(gid < uint2(uniforms.viewport_width, uniforms.viewport_height));
    each(0U, uint(metal::all(gid < uint2(output.get_width(), output.get_height()))), 1U, [&](const uint) { output.write(inside ? resolve() : background, gid); });
}
