#include <metal_stdlib>

#include "flares.h"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Row {
    enum Lane : uint { height, slope, stop, stop_slope, rim, rim_slope, light, spherical, coma, coma_growth, growth, astigmatism, distortion, count };

    metal::array<float4, count> lanes;

    static_assert(count == uint(imaging_reflection_columns), "The table holds every lane");
};

struct Reflection_step {
    uint index;
    float4 before;
    float4 after;
    float distance;
    bool mirrored;
};

struct Lamp_sample {
    float4 light;
    float inside;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto dotted(const metal::float2x4 left, const metal::float2x4 right) -> float4 { return left[0] * right[0] + left[1] * right[1]; }

inline auto scaled(const float4 factor, const metal::float2x4 vector) -> metal::float2x4 { return metal::float2x4(factor * vector[0], factor * vector[1]); }

inline auto clear_of(const metal::texture2d<float, metal::access::read> depth, const uint2 pixel, const float distance) -> bool {
    const float surface = depth.read(pixel).r;
    return !(is_surface(surface) && surface < distance);
}

// --- [TRACE]

struct Reflection_path {
    constant imaging_lens_prescription& lens;
    Wavelengths at;
    uint near;
    uint far;

    auto behind(const uint face) const -> float4 { return face == 0U ? float4(1.0F) : refractive_index(lens.faces[face - 1U].index, lens.faces[face - 1U].dispersion)(at); }

    auto operator()(const uint step) const -> Reflection_step {
        const bool returning = step > far && step <= 2U * far - near;
        const bool mirrored = step == far || step == 2U * far - near;
        const uint index = step <= far ? step : returning ? 2U * far - step : step - 2U * (far - near);
        const float4 front = behind(index);
        const float4 back = behind(index + 1U);
        const float4 before = returning ? -back : front;
        const float distance = returning != mirrored ? -lens.faces[metal::max(index, 1U) - 1U].thickness : lens.faces[index].thickness;
        return {index, before, mirrored ? -before : returning ? -front : back, distance, mirrored};
    }

    auto bent(const Reflection_step step, const metal::float4x4 ray) const -> metal::float4x4 {
        const float curvature = lens.faces[step.index].curvature;
        const metal::float2x4 place(ray[0], ray[1]);
        const metal::float2x4 slope(ray[2], ray[3]);
        const float4 facing = 1.0F - curvature * dotted(place, slope);
        const float4 squared = curvature * dotted(place, place);
        const float4 leaning = 1.0F + dotted(slope, slope);
        const float4 depth = squared / (facing + metal::sqrt(facing * facing - curvature * squared * leaning));
        const metal::float2x4 point = place + scaled(depth, slope);
        const metal::float2x4 normal = -curvature * point;
        const float4 forward = metal::copysign(metal::rsqrt(leaning), step.before);
        const float4 upright = 1.0F - curvature * depth;
        const float4 along = forward * (dotted(slope, normal) + upright);
        const float4 ratio = step.mirrored ? float4(1.0F) : metal::abs(step.before / step.after);
        const float4 inside = metal::copysign(metal::sqrt(1.0F - ratio * ratio * (1.0F - along * along)), along);
        const float4 added = step.mirrored ? -2.0F * along : inside - ratio * along;
        const metal::float2x4 onward = scaled(1.0F / (ratio * forward + added * upright), scaled(ratio * forward, slope) + scaled(added, normal));
        const metal::float2x4 next = point + scaled(step.distance - depth, onward);
        return metal::float4x4(next[0], next[1], onward[0], onward[1]);
    }
};

inline auto reflection_light() -> Spectral_sample { return with<&shading_spectrum_samples::count>(shading_spectrum_samples(shading_spectrum_samples_visible), 4U)(0U); }

inline auto traced_row(constant imaging_lens_prescription& lens, const uint index) -> Row {
    constexpr float small = 0x1p-7F;
    const Wavelengths at = reflection_light().at;
    const uint far = uint(metal::rint(metal::sqrt(float(2U * index + 2U))));
    const uint near = index - far * (far - 1U) / 2U;
    const uint count = metal::min(lens.count, uint(imaging_lens_face_limit));
    const Reflection_path path{lens, at, near, far};
    const Reflection_path through{lens, at, count, count};
    const Steps<3U * uint(imaging_lens_face_limit)> steps(far < count ? count + 2U * (far - near) : 0U);
    const float extent = lens.faces[0].extent;

    struct Crossed {
        metal::float4x4 ray;
        metal::float2x4 stop;
        metal::float2x4 rim;
        float4 light;
        float2 clipped;
    };

    const metal::float4x4 paraxial(float4(small * extent), float4(0.0F), float4(0.0F), float4(small));
    const auto opened = [&](const uint step, const Crossed held) __attribute__((always_inline)) {
        const bool stop = lens.faces[step].blades != 0U;
        return Crossed{through.bent(through(step), held.ray), held.stop, held.rim, stop ? held.ray[0] / (small * extent) : held.light, held.clipped};
    };
    const float4 opening = fold(Steps<uint(imaging_lens_face_limit)>(count), Crossed{paraxial, metal::float2x4(0.0F), metal::float2x4(0.0F), 0.0F, 0.0F}, opened).light;
    const auto most = [](const float4 values) {
        const float2 pair = metal::max(metal::abs(values.xy), metal::abs(values.zw));
        return metal::max(pair.x, pair.y);
    };
    const auto crossed = [&](const uint number, const Crossed held) __attribute__((always_inline)) {
        const Reflection_step step = path(number);
        const imaging_lens_face face = lens.faces[step.index];
        const metal::float2x4 here(held.ray[0] / small, held.ray[1] / small);
        const auto tighter = [&](const metal::float2x4 clip, const float4 edge) {
            const metal::float2x4 share = scaled(safe_div(float4(1.0F), edge), here);
            const bool4 closer = metal::abs(share[0]) > metal::abs(clip[0]);
            return metal::float2x4(metal::select(clip[0], share[0], closer), metal::select(clip[1], share[1], closer));
        };
        const bool stop = face.blades != 0U;
        const float ambient = 0.25F * metal::dot(path.behind(step.index), float4(1.0F));
        const float4 reflectance = stop ? float4(0.0F) : film_light(1.0F, at, face.coating, Phasor(path.behind(step.index + 1U)), ambient).reflected;
        return Crossed{
            path.bent(step, held.ray),
            stop ? tighter(held.stop, opening) : held.stop,
            stop ? held.rim : tighter(held.rim, float4(face.extent)),
            held.light * (step.mirrored ? reflectance : 1.0F - reflectance),
            metal::max(held.clipped, float2(most(here[0]), most(here[1])) * safe_div(1.0F, face.extent))
        };
    };
    const Crossed ended = fold(steps, Crossed{paraxial, metal::float2x4(0.0F), metal::float2x4(0.0F), far < count ? extent * extent : 0.0F, 0.0F}, crossed);
    const float4 height = ended.ray[0] / small;
    const float4 slope = ended.ray[1] / small;
    const float edge = 0.7F / metal::max(ended.clipped.x, 1.0F);
    const float lean = metal::min(0.5F / metal::max(ended.clipped.y, FLT_MIN), 0.2F);
    const auto astray = [&](const float2 place, const float2 angle) {
        const metal::float4x4 start(float4(place.x * extent), float4(place.y * extent), float4(angle.x), float4(angle.y));
        const metal::float4x4 landed = fold(steps, start, [&](const uint number, const metal::float4x4 ray) { return path.bent(path(number), ray); });
        return metal::float2x4(landed[0] - place.x * height - angle.x * slope, landed[1] - place.y * height - angle.y * slope);
    };
    const auto finite = [](const float4 value) { return metal::select(float4(0.0F), value, metal::isfinite(value)); };
    const float4 straight = astray(float2(edge, 0.0F), float2(0.0F))[0];
    const metal::float2x4 across = astray(float2(edge, 0.0F), float2(0.0F, lean));
    const float4 middle = astray(float2(0.0F), float2(0.0F, lean))[1];
    const float4 toward = astray(float2(edge, 0.0F), float2(lean, 0.0F))[0];
    const float4 away = astray(float2(-edge, 0.0F), float2(lean, 0.0F))[0];
    const float4 coma = (across[1] - middle) / (lean * edge * edge);
    const float4 growth = (across[0] - straight) / (edge * lean * lean);
    return {
        {{height,
            slope,
            ended.stop[0],
            ended.stop[1],
            ended.rim[0],
            ended.rim[1],
            ended.light,
            finite(straight / (edge * edge * edge)),
            finite(coma),
            finite((0.5F * (toward + away) - middle) / (lean * edge * edge) - coma),
            finite(growth),
            finite((0.5F * (toward - away) - straight) / (edge * lean * lean) - growth),
            finite(middle / (lean * lean * lean))}}
    };
}

// --- [GHOSTS]

struct Ghost {
    Row row;
    metal::float2x4 angle;
    float4 size;
    float4 shift;

    [[gnu::always_inline]] static auto of(const shading_texture_table table, const uint index, const metal::float2x4 angle, const float least) -> Ghost {
        const Row row{collected<uint(Row::count)>([&](const uint lane) { return table.read(uint2(lane, index)); })};
        const float4 squared = dotted(angle, angle);
        const float4 size = row.lanes[Row::height] + row.lanes[Row::growth] * squared;
        return {row, angle, metal::copysign(metal::max(metal::abs(size), least), size), row.lanes[Row::slope] + row.lanes[Row::distortion] * squared};
    }

    auto lane(const uint index) const -> float4 { return row.lanes[index]; }

    auto landed(const metal::float2x4 pupil) const -> metal::float2x4 {
        const float4 squared = dotted(pupil, pupil);
        const float4 along = dotted(pupil, angle);
        return scaled(size + lane(Row::spherical) * squared + lane(Row::coma_growth) * along, pupil) + scaled(shift + lane(Row::coma) * squared + lane(Row::astigmatism) * along, angle);
    }

    auto spreading(const metal::float2x4 pupil) const -> metal::float4x4 {
        const metal::float2x4 grows = scaled(2.0F * lane(Row::spherical), pupil) + scaled(lane(Row::coma_growth), angle);
        const metal::float2x4 draws = scaled(2.0F * lane(Row::coma), pupil) + scaled(lane(Row::astigmatism), angle);
        const float4 scale = size + lane(Row::spherical) * dotted(pupil, pupil) + lane(Row::coma_growth) * dotted(pupil, angle);
        return {
            scale + pupil[0] * grows[0] + angle[0] * draws[0], pupil[0] * grows[1] + angle[0] * draws[1], pupil[1] * grows[0] + angle[1] * draws[0], scale + pupil[1] * grows[1] + angle[1] * draws[1]
        };
    }
};

struct Lens_reflections {
    static constexpr constant uint word_bits = uint(sizeof(uint) * CHAR_BIT);
    static constexpr constant uint words = (uint(imaging_reflection_limit) + word_bits - 1U) / word_bits;

    imaging_iris iris;
    shading_texture_table table;
    metal::float2x4 angle;
    float2 axis;
    float pixel;
    float lamp;
    float spread;
    float entrance;

    static auto of(const thread imaging_lens& lens, const shading_texture_table table, const float2 source, const float radius, const float2 extent) -> Lens_reflections {
        const float pixel = lens.focus.sensor_height / extent.y;
        const float2 axis = lens.axis(extent);
        const float2 angle = pixel * (source - axis) / lens.focus.focal_length;
        const float lamp = pixel * radius * metal::min(extent.x, extent.y);
        return {lens.pupil.iris, table, metal::float2x4(float4(angle.x), float4(angle.y)), axis, pixel, lamp, lamp / lens.focus.focal_length, 0.5F * lens.focus.focal_length / lens.focus.f_number};
    }

    auto near(const uint word, const float2 middle, const float2 half_size) const -> uint {
        const uint first = word * word_bits;
        const float2 point = pixel * (middle - axis);
        const float leaning = metal::length(float2(angle[0].x, angle[1].x)) + spread;
        const float opening = entrance * iris.circumradius / metal::min(iris.squeeze, 1.0F);
        return fold(Steps<word_bits>(metal::subsat(table.get_height(), first)), 0U, [&](const uint bit, const uint held) {
            const Ghost ghost = Ghost::of(table, first + bit, angle, pixel);
            const auto size_of = [&](const uint lane) { return metal::abs(ghost.lane(lane)); };
            const auto passed = [&](const uint lane, const float edge) { return safe_div(edge + leaning * size_of(lane + 1U), size_of(lane), float4(1.0F)); };
            const float4 radius = metal::min(metal::min(passed(Row::stop, opening), passed(Row::rim, 1.0F)), 1.0F);
            const float4 bend = radius * size_of(Row::spherical) + leaning * (size_of(Row::coma) + size_of(Row::coma_growth));
            const float4 reach = radius * (metal::abs(ghost.size) + leaning * leaning * size_of(Row::astigmatism) + radius * bend) + metal::abs(ghost.shift) * spread + 2.0F * pixel;
            const metal::float2x4 beside(
                metal::max(metal::abs(point.x - ghost.shift * angle[0]) - pixel * half_size.x, 0.0F), metal::max(metal::abs(point.y - ghost.shift * angle[1]) - pixel * half_size.y, 0.0F));
            return metal::insert_bits(held, uint(metal::any(ghost.lane(Row::light) > 0.0F && dotted(beside, beside) < reach * reach)), bit, 1U);
        });
    }

    template <typename Glass>
    auto light(const float2 at, const uint (&rows)[words], const Glass glass) const -> float3 {
        const float2 place = pixel * (at - axis);
        const metal::float2x4 point(float4(place.x), float4(place.y));
        const float arriving = M_PI_F * lamp * lamp / (iris_area(iris) * entrance * entrance);
        const float obstruction = metal::saturate(iris.obstruction);
        const auto outline = iris_outline(iris);
        const Seen_bundle colors = seen_bundle(reflection_light());
        const auto seen = [&](const uint index) {
            const Ghost ghost = Ghost::of(table, index, angle, pixel);
            const auto bounded = [](const metal::float2x4 pupil) { return scaled(1.25F * metal::rsqrt(metal::max(dotted(pupil, pupil), 1.5625F)), pupil); };
            const metal::float2x4 pupil = fold(Steps<4U>(), bounded(scaled(1.0F / ghost.size, point - scaled(ghost.shift, angle))), [&](const uint, const metal::float2x4 held) {
                const metal::float2x4 missed = ghost.landed(held) - point;
                const metal::float4x4 slope = ghost.spreading(held);
                const float4 step = safe_div(float4(1.0F), slope[0] * slope[3] - slope[1] * slope[2]);
                return bounded(held - scaled(step, metal::float2x4(slope[3] * missed[0] - slope[1] * missed[1], slope[0] * missed[1] - slope[2] * missed[0])));
            });
            const metal::float2x4 missed = ghost.landed(pupil) - point;
            const metal::float4x4 slope = ghost.spreading(pupil);
            const float4 narrow = pixel * (metal::abs(ghost.size) + pixel);
            const float4 blur = ghost.shift * spread;
            const float4 area = metal::max(metal::max(metal::abs(slope[0] * slope[3] - slope[1] * slope[2]), narrow), blur * blur);
            const float4 grain = pixel * metal::rsqrt(area);
            const auto softness = [&](const metal::float2x4 clip) { return metal::abs(clip[0]) * grain + 2.0F * spread * metal::abs(clip[1] - clip[0] * ghost.shift / ghost.size); };
            const auto inside = [&](const float edge, const float4 distance, const metal::float2x4 clip)
                                    __attribute__((always_inline)) { return metal::saturate(0.5F + safe_div(edge - distance, softness(clip), metal::copysign(float4(1.0F), edge - distance))); };
            const auto placed = [&](const metal::float2x4 clip) { return scaled(clip[0], pupil) + scaled(clip[1], angle); };
            const auto disc = [&](const metal::float2x4 clip) __attribute__((always_inline)) {
                const metal::float2x4 spot = placed(clip);
                return inside(1.0F, metal::sqrt(dotted(spot, spot)), clip);
            };
            const auto passed = [&](const float4 entered) {
                const metal::float2x4 stop(ghost.lane(Row::stop) / entrance, ghost.lane(Row::stop_slope) / entrance);
                const metal::float2x4 spot = placed(stop);
                const float4 rim = lanes_of<4, float>([&](const int lane) { return outline(float2(spot[0][lane], spot[1][lane])).x; });
                const float4 open = inside(1.0F, rim, stop) - metal::select(float4(0.0F), inside(obstruction, rim, stop), obstruction > 0.0F && stop[0] != 0.0F);
                const float4 grown = softness(stop);
                const float4 through = lanes_of<4, float>([&](const int lane) { return glass(float2(iris.squeeze * spot[0][lane], spot[1][lane]), grown[lane]).a; });
                return colors(ghost.lane(Row::light) * entered * disc({ghost.lane(Row::rim), ghost.lane(Row::rim_slope)}) * open * through * arriving / area);
            };
            const float4 entered = metal::select(float4(0.0F), disc({float4(1.0F), float4(0.0F)}), dotted(missed, missed) <= 4.0F * narrow);
            return metal::any(entered > 0.0F) ? passed(entered) : float3(0.0F);
        };

        struct Gathered {
            float3 light;
            uint rows;
        };

        const auto gathered = [&](const uint word, const float3 before) {
            return fold(Steps<word_bits>(metal::popcount(rows[word])), Gathered{before, rows[word]}, [&](const uint, const Gathered held) {
                return Gathered{held.light + seen(word * word_bits + metal::ctz(held.rows)), held.rows & (held.rows - 1U)};
            }).light;
        };
        return metal::max(fold(Steps<words>(), float3(0.0F), gathered), 0.0F);
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_lens_reflections(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant imaging_lens_prescription& glass [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Row row = traced_row(glass, position.y);
    each(Steps<uint(Row::count)>(), [&](const uint lane) { output.write(row.lanes[lane], uint2(lane, position.y)); });
}

[[kernel]] void imaging_lamp_measure(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant imaging_lamp* lamps [[buffer(0)]],
    constant imaging_flare_part& placement [[buffer(1)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position();
    const imaging_flare_part part = placement;
    const imaging_lamp lamp = lamps[position.x];
    const float3 source = anchor_point(lamp.anchor);
    const bool pictured = !metal::is_null_texture(scene);
    const float2 extent = float2(pictured ? texture_extent(scene) : texture_extent(depth));
    const float2 middle = part.placed(source.xy) * extent / float2(part.whole);
    const float radius = lamp.radius * metal::min(extent.x, extent.y);
    const Steps<uint(imaging_lamp_taps)> taps(metal::max(4.0F * M_PI_F * radius * radius, 64.0F));
    const Lamp_sample seen = fold(taps, Lamp_sample{float4(0.0F), 0.0F}, [&](const uint index, const Lamp_sample held) {
        const float2 at = middle + radius * fibonacci_point(index, taps.count).disc();
        const bool inside = metal::all(at >= 0.0F && at < extent);
        const bool shown = inside && (metal::is_null_texture(depth) || clear_of(depth, uint2(at), source.z));
        const float4 light = shown ? float4(pictured ? scene.sample(linear, at).rgb : float3(0.0F), 1.0F) : float4(0.0F);
        return Lamp_sample{held.light + light, held.inside + float(inside)};
    });
    const float shown = metal::isnan(source.z) ? 0.0F : safe_div(seen.light.a, seen.inside, 1.0F);
    const float measured = pictured && seen.inside > 0.0F ? lamp.measured : 0.0F;
    const float3 read = seen.light.rgb / metal::max(seen.light.a, 1.0F);
    output.write(float4(shown * float3(lamp.light) * metal::mix(float3(1.0F), read, measured), shown), position);
}

[[kernel]] void imaging_flare_draw(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> before [[texture(1)]],
    metal::texture2d<float, metal::access::read> measured [[texture(2)]],
    shading_texture_table table [[texture(3)]],
    metal::texture2d<float, metal::access::sample> opening [[texture(4)]],
    constant imaging_flare& parameters [[buffer(0)]],
    constant imaging_lamp* lamps [[buffer(1)]],
    constant uint& place [[buffer(2)]],
    constant imaging_flare_element* elements [[buffer(3)]],
    constant imaging_flare_part& placement [[buffer(4)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint lane [[thread_index_in_threadgroup]]) {
    threadgroup uint rows[Lens_reflections::words];
    const uint2 position = grid_position();
    const imaging_flare_part part = placement;
    const imaging_flare flare = parameters;
    const imaging_lamp lamp = lamps[place];
    const float2 extent(part.whole);
    const float2 at = part.placed(shading::sample_position(position));
    const float3 source = anchor_point(lamp.anchor);
    const float2 middle = part.placed(source.xy);
    const float4 stated = metal::isnan(source.z) ? float4(0.0F) : float4(float3(lamp.light), 1.0F);
    const float4 shown = read_or(measured, uint2(place, 0U), stated);
    const bool lit = metal::any(shown.rgb > 0.0F);
    const auto glass = opening_glass(opening, flare.lens.pupil.iris.circumradius);
    const auto reflected = [&] {
        const Lens_reflections reflections = Lens_reflections::of(flare.lens, table, middle, lamp.radius, extent);
        const float2 half_size = 0.5F * float2(size);
        const uint lanes = size.x * size.y;
        each(Steps<Lens_reflections::words>((Lens_reflections::words + lanes - 1U - lane) / lanes), [&](const uint turn) {
            const uint word = lane + turn * lanes;
            rows[word] = reflections.near(word, part.placed(float2(position - local) + half_size), half_size);
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return flare.reflected * reflections.light(at, rows, glass);
    };
    const auto drawn = [&] {
        const Flare_view view = Flare_view::of(flare, lamp.radius, middle, shown.a, at, extent);
        return flare_elements(view, flare.elements, glass, elements);
    };
    const float3 traced = lit && flare.reflected > 0.0F && lamp.radius > 0.0F && !metal::is_null_texture(table) ? reflected() : float3(0.0F);
    output.write(read_or(before, position, float4(0.0F)) + float4(lit ? shown.rgb * (traced + drawn()) : float3(0.0F), 0.0F), position);
}

[[kernel]] void imaging_ghost_draw(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> before [[texture(1)]],
    metal::texture2d<float, metal::access::sample> levels [[texture(2)]],
    constant imaging_ghost_copies& parameters [[buffer(0)]],
    constant imaging_flare_part& placement [[buffer(1)]]) {
    constexpr metal::sampler outside_dark(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_zero);
    const uint2 position = grid_position();
    const imaging_flare_part part = placement;
    const imaging_ghost_copies ghosts = parameters;
    const float2 extent(part.whole);
    const float2 offset = part.placed(shading::sample_position(position)) - 0.5F * extent;
    const float texels = float(texture_extent(levels).x) / extent.x;
    const Steps<uint(imaging_ghost_limit)> steps(ghosts.count);
    const float3 light = fold(steps, float3(0.0F), [&](const uint copy, const float3 held) {
        const float share = float(copy) / float(metal::max(steps.count, 2U) - 1U);
        const float size = metal::mix(ghosts.sizes.x, ghosts.sizes.y, share);
        const float2 edge = 0.5F * extent * metal::abs(size);
        const float2 low = metal::max(offset - 0.5F, -edge);
        const float2 high = metal::min(offset + 0.5F, edge);
        const float2 area = metal::max(high - low, 0.0F);
        const auto imaged = [&] {
            const float2 middle = 0.5F * (low + high) / (size * extent);
            const float deviation = metal::max(metal::min(extent.x, extent.y) * metal::mix(ghosts.softness.x, ghosts.softness.y, share), 0.866F) / metal::abs(size);
            const auto shifted = [&](const float shift) { return levels.sample(outside_dark, (1.0F + shift) * middle + 0.5F, metal::level(imaging_downsample_level(texels * deviation))).rgb; };
            const float3 seen = ghosts.shift == 0.0F ? shifted(0.0F) : float3(shifted(-ghosts.shift).r, shifted(0.0F).g, shifted(ghosts.shift).b);
            const float3 coating = metal::select(float3(1.0F - ghosts.modulation), float3(1.0F), copy % 3U == uint3(0U, 1U, 2U));
            return metal::max(1.0F - metal::length_squared(2.0F * middle), 0.0F) * area.x * area.y * coating * seen;
        };
        return metal::all(area > 0.0F) ? held + imaged() : held;
    });
    output.write(read_or(before, position, float4(0.0F)) + float4(light / float(metal::max(steps.count, 1U)), 0.0F), position);
}

[[kernel]] void imaging_shafts_select(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant imaging_shafts& shafts [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(clear_of(depth, position, anchor_point(shafts.lamp.anchor).z) ? float4(light.read(position).rgb, 1.0F) : float4(0.0F), position);
}

[[kernel]] void imaging_shafts_gather(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> before [[texture(1)]],
    metal::texture2d<float, metal::access::sample> levels [[texture(2)]],
    constant imaging_shafts& parameters [[buffer(0)]],
    constant imaging_flare_part& placement [[buffer(1)]]) {
    constexpr metal::sampler clamped(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position();
    const imaging_flare_part part = placement;
    const imaging_shafts shafts = parameters;
    const float texels = float(texture_extent(levels).x) / part.whole.x;
    const auto tap = [&](const float2 point, const float radius, const float2) {
        const float2 at = part.placed(point) / float2(part.whole);
        const auto read = [&] { return levels.sample(clamped, at, metal::level(imaging_downsample_level(0.5F * texels * radius))); };
        return metal::all(at >= 0.0F && at < 1.0F) ? read() : float4(0.0F, 0.0F, 0.0F, 1.0F);
    };
    output.write(read_or(before, position, float4(0.0F)) + shaft_light(shafts, shading::sample_position(position), part.side(), tap), position);
}
