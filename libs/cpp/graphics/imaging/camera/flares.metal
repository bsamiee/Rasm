#include <metal_stdlib>

#include "flares.h"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool reflections_stated [[function_constant(imaging_flare_constant_reflections)]];
constant bool cylindrical_stated [[function_constant(imaging_flare_constant_cylindrical)]];

static inline auto cylindrical() -> bool { return is_function_constant_defined(cylindrical_stated) && cylindrical_stated; }

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Row {
    enum Lane : uint { height, slope, stop, stop_slope, rim, rim_slope, light, spherical, coma, coma_growth, growth, astigmatism, distortion, rims, blades, count };

    metal::array<float4, count> lanes;

    static_assert(count == uint(imaging_reflection_columns), "The table holds every lane");
};

struct Clip_pair {
    static constexpr constant float leaning = 0.17F;
    static constexpr constant float open = 0x1p30F;

    float4 clips MEANING("Height and slope of the clip that bounds a leaning ghost from below, then of the one that bounds it from above") = 0.0F;
    float2 ends = float2(-open, open);

    auto met(const float2 clip) const -> Clip_pair {
        const float from = -leaning * safe_div(clip.y, clip.x);
        const float reach = safe_div(1.0F, metal::abs(clip.x), open);
        const float2 own(from - reach, from + reach);
        const bool2 closer(own.x > ends.x, own.y < ends.y);
        return {float4(metal::select(clips.xy, clip, bool2(closer.x)), metal::select(clips.zw, clip, bool2(closer.y))), metal::select(ends, own, closer)};
    }

    MEANING("Part of the pupil that remains between them at an angle, by the size of an opening and the spread of a lamp") static auto remaining(
        const float4 clips, const float angle, const float edge, const float spread) -> float2 {
        const float2 from = -angle * safe_div(clips.yw, clips.xz);
        const float2 reach = safe_div(edge + spread * metal::abs(clips.yw), metal::abs(clips.xz), float2(open));
        return float2(metal::max(from.x - reach.x, from.y - reach.y), metal::min(from.x + reach.x, from.y + reach.y));
    }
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

template <typename Axis>
inline auto by_axis(const Axis axis) -> metal::float2x4 {
    return metal::float2x4(axis(0), axis(1));
}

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
    int alone MEANING("Axis whose curvature counts both ways, as each axis of a face bends rays near the middle by itself. Below 0 for faces as they are") = -1;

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

    MEANING("Curvature of a face along each axis") auto bends(const uint face) const -> float2 {
        const float2 own(lens.faces[face].curvature + lens.faces[face].cylinder, lens.faces[face].curvature);
        return alone < 0 ? own : float2(own[alone]);
    }

    auto bent(const Reflection_step step, const metal::float4x4 ray) const -> metal::float4x4 {
        const float2 curvature = bends(step.index);
        const float deepest = metal::abs(curvature.x) > metal::abs(curvature.y) ? curvature.x : curvature.y;
        const auto curved = [&](const metal::float2x4 lanes) { return metal::float2x4(curvature.x * lanes[0], curvature.y * lanes[1]); };
        const metal::float2x4 place(ray[0], ray[1]);
        const metal::float2x4 slope(ray[2], ray[3]);
        const float4 facing = 1.0F - dotted(curved(place), slope);
        const float4 squared = dotted(curved(place), place);
        const float4 leaning = 1.0F + dotted(slope, slope);
        const float4 depth = squared / (facing + metal::sqrt(facing * facing - squared * (dotted(curved(slope), slope) + deepest)));
        const metal::float2x4 point = place + scaled(depth, slope);
        const metal::float2x4 lean = -1.0F * curved(point);
        const float4 rise = 1.0F - deepest * depth;
        const float4 length = metal::rsqrt(dotted(lean, lean) + rise * rise);
        const metal::float2x4 normal = scaled(length, lean);
        const float4 upright = length * rise;
        const float4 forward = metal::copysign(metal::rsqrt(leaning), step.before);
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

[[gnu::always_inline]] inline auto traced_row(constant imaging_lens_prescription& lens, const uint index, const int axis) -> Row {
    return by_reference([&]() __attribute__((always_inline)) -> Row {
        const float small = cylindrical() ? 0x1p-12F : 0x1p-7F;
        const uint last = cylindrical() ? 1U : 0U;
        const Steps<2U> axes(last + 1U);
        const Wavelengths at = reflection_light().at;
        const uint far = uint(metal::rint(metal::sqrt(float(2U * index + 2U))));
        const uint near = index - far * (far - 1U) / 2U;
        const uint count = metal::min(lens.count, uint(imaging_lens_face_limit));
        const Steps<3U * uint(imaging_lens_face_limit)> steps(far < count ? count + 2U * (far - near) : 0U);
        const float extent = lens.faces[0].extent > 0.0F
                                 ? lens.faces[0].extent
                                 : fold(Steps<uint(imaging_lens_face_limit)>(count), 0.0F, [&](const uint step, const float held) { return held > 0.0F ? held : lens.faces[step].extent; });
        const metal::float4x4 paraxial(float4(small * extent), float4(0.0F), float4(0.0F), float4(small));

        struct Passing {
            metal::float4x4 ray;
            float4 opening;
        };

        struct Crossed {
            metal::float4x4 ray;
            metal::float2x4 stop;
            metal::float2x4 rim;
            float4 light;
            float2 clipped;
            Clip_pair rims;
            Clip_pair blades;
        };

        // --- [NEAR_THE_AXIS]

        metal::array<Passing, 2> passing;
        each(axes, [&](const uint own) {
            const Reflection_path through{lens, at, count, count, int(own)};
            passing[own] = fold(Steps<uint(imaging_lens_face_limit)>(count), Passing{paraxial, 0.0F}, [&](const uint step, const Passing held) {
                return Passing{through.bent(through(step), held.ray), lens.faces[step].blades != 0U ? safe_div(held.ray[0], float4(small * extent)) : held.opening};
            });
        });
        const float4 opening = passing[last].opening;
        const float widened = axis == 0 && cylindrical() ? 0.25F * metal::dot(safe_div(passing[0].ray[2], passing[1].ray[2], float4(1.0F)), float4(1.0F)) : 1.0F;
        const auto most = [](const float4 values) {
            const float2 pair = metal::max(metal::abs(values.xy), metal::abs(values.zw));
            return metal::max(pair.x, pair.y);
        };
        const auto mean = [](const float4 values) { return metal::dot(values, float4(0.25F)); };
        const float stated = fold(Steps<uint(imaging_lens_face_limit)>(count), 0.0F, [&](const uint step, const float held) { return lens.faces[step].blades != 0U ? lens.faces[step].extent : held; });
        const float widest = stated > 0.0F ? stated : mean(opening) * extent;
        metal::array<Crossed, 2> crossed;
        each(axes, [&](const uint own) {
            const Reflection_path path{lens, at, near, far, int(own)};
            const Crossed start{paraxial, metal::float2x4(0.0F), metal::float2x4(0.0F), far < count ? extent * extent : 0.0F, 0.0F, {}, {}};
            crossed[own] = fold(steps, start, [&](const uint number, const thread Crossed& held) __attribute__((always_inline)) {
                return by_reference([&]() __attribute__((always_inline)) {
                    const Reflection_step step = path(number);
                    const imaging_lens_face face = lens.faces[step.index];
                    const metal::float2x4 here(held.ray[0] / small, held.ray[1] / small);
                    const auto tighter = [&](const metal::float2x4 clip, const float4 edge) {
                        const metal::float2x4 share = scaled(safe_div(float4(1.0F), edge), here);
                        const bool4 closer = metal::abs(share[0]) > metal::abs(clip[0]);
                        return metal::float2x4(metal::select(clip[0], share[0], closer), metal::select(clip[1], share[1], closer));
                    };
                    const bool stop = face.blades != 0U;
                    const float2 middle(mean(here[0]), mean(here[1]));
                    const float ambient = 0.25F * metal::dot(path.behind(step.index), float4(1.0F));
                    const float4 reflectance = stop ? float4(0.0F) : film_light(1.0F, at, face.coating, Phasor(path.behind(step.index + 1U)), ambient).reflected;
                    return Crossed{
                        path.bent(step, held.ray),
                        stop ? tighter(held.stop, opening) : held.stop,
                        stop ? held.rim : tighter(held.rim, float4(face.extent)),
                        held.light * (step.mirrored ? reflectance : 1.0F - reflectance),
                        metal::max(held.clipped, float2(most(here[0]), most(here[1])) * safe_div(1.0F, face.extent)),
                        !stop && face.extent > 0.0F ? held.rims.met(middle / face.extent) : held.rims,
                        stop && widest != 0.0F ? held.blades.met(middle / widest) : held.blades
                    };
                });
            });
        });
        const thread Crossed& ended = crossed[cylindrical() ? uint(axis) : 0U];
        const auto pupil_of = [&](const uint own) {
            const metal::float2x4 rim = crossed[own].rim;
            return metal::float2x4(metal::select(float4(1.0F), rim[0], rim[0] != 0.0F), rim[1]);
        };
        const metal::float2x4 front(float4(1.0F), float4(0.0F));
        const metal::array<metal::float2x4, 2> pupils{{cylindrical() ? pupil_of(0U) : front, cylindrical() ? pupil_of(1U) : front}};
        const auto centered = [&](const uint own, const metal::float2x4 clip) {
            const float4 height = clip[0] / pupils[own][0];
            return metal::float2x4(height, clip[1] - height * pupils[own][1]);
        };
        const auto bounded = [&](const uint own, const float4 clips) {
            const float2 height = safe_div(clips.xz, float2(mean(pupils[own][0])));
            return float4(height, clips.yw - height * mean(pupils[own][1])).xzyw;
        };

        // --- [BENDS]

        constexpr float farthest = 0.2F;
        const auto walked = [&](const uint own, const float held) {
            const metal::float2x4 stop = centered(own, crossed[own].stop);
            const float4 blades = bounded(own, crossed[own].blades.clips);
            const float2 shifts = metal::abs(safe_div(blades.yw, blades.xz));
            return metal::max3(held, most(safe_div(stop[1], stop[0])), metal::max(shifts.x, shifts.y));
        };
        const float edge = cylindrical() ? 0.7F : 0.7F / metal::max(ended.clipped.x, 1.0F);
        const float lean = metal::min(cylindrical() ? 5.0F / fold(axes, 1.0F, walked) : 0.5F / metal::max(ended.clipped.y, FLT_MIN), farthest);
        const Reflection_path path{lens, at, near, far};
        const float4 height = ended.ray[0] / small;
        const float4 slope = ended.ray[1] / small;
        const auto astray = [&](const float2 place, const float2 angle) {
            const metal::float2x4 start = by_axis([&](const int own) { return (place[own] - angle[own] * pupils[uint(own)][1]) / pupils[uint(own)][0]; });
            const metal::float4x4 sent(extent * start[0], extent * start[1], float4(angle.x), float4(angle.y));
            const metal::float4x4 landed = fold(steps, sent, [&](const uint number, const metal::float4x4 ray) { return path.bent(path(number), ray); });
            return landed[axis] - start[axis] * height - angle[axis] * slope;
        };

        enum Probe : uint { level, inner, toward, away, beside, aslant, probes };

        const metal::array<float4, probes> starts{
            {float4(1.0F, 0.0F, 0.0F, 0.0F),
                float4(0.0F, 0.0F, 1.0F, 0.0F),
                float4(1.0F, 0.0F, 1.0F, 0.0F),
                float4(-1.0F, 0.0F, 1.0F, 0.0F),
                float4(0.0F, 1.0F, 1.0F, 0.0F),
                float4(1.0F, 0.0F, 0.0F, 1.0F)}
        };
        metal::array<float4, probes> missed;
        each(Steps<probes>(), [&](const uint probe) {
            const float4 own = axis == 0 ? starts[probe] : starts[probe].yxwz;
            missed[probe] = astray(edge * own.xy, lean * own.zw);
        });
        const float4 straight = missed[level];
        const float4 middle = missed[inner];
        const auto finite = [&](const float4 value) { return widened * metal::select(float4(0.0F), value, metal::isfinite(value)); };
        const float4 coma = (missed[beside] - middle) / (lean * edge * edge);
        const float4 growth = (missed[aslant] - straight) / (edge * lean * lean);
        const metal::float2x4 landing = centered(uint(axis), metal::float2x4(height, slope));
        const metal::float2x4 stop = centered(uint(axis), ended.stop);
        const metal::float2x4 rim = cylindrical() ? metal::float2x4(0.0F) : ended.rim;
        return {
            {{widened * landing[0],
                widened * landing[1],
                stop[0],
                stop[1],
                rim[0],
                rim[1],
                ended.light / metal::abs(pupils[0][0] * pupils[1][0]),
                finite(straight / (edge * edge * edge)),
                finite(coma),
                finite((0.5F * (missed[toward] + missed[away]) - middle) / (lean * edge * edge) - coma),
                finite(growth),
                finite((0.5F * (missed[toward] - missed[away]) - straight) / (edge * lean * lean) - growth),
                finite(middle / (lean * lean * lean)),
                bounded(uint(axis), ended.rims.clips),
                safe_div(widest, mean(opening)) * bounded(uint(axis), ended.blades.clips)}}
        };
    });
}

// --- [GHOSTS]

struct Ghost {
    metal::array<Row, 2> rows;
    metal::float2x4 angle;
    metal::float2x4 size;
    metal::float2x4 shift;

    [[gnu::always_inline]] static auto of(const shading_texture_table table, const uint index, const metal::float2x4 angle, const float least) -> Ghost {
        const auto read = [&](const uint first) __attribute__((always_inline)) { return Row{collected<uint(Row::count)>([&](const uint lane) { return table.read(uint2(first + lane, index)); })}; };
        const Row wide = read(0U);
        const Row tall = cylindrical() ? read(uint(Row::count)) : wide;
        const float4 squared = dotted(angle, angle);
        const auto grown = [&](const thread Row& row) {
            const float4 scaled_height = row.lanes[Row::height] + row.lanes[Row::growth] * squared;
            return metal::copysign(metal::max(metal::abs(scaled_height), least), scaled_height);
        };
        const auto moved = [&](const thread Row& row) { return row.lanes[Row::slope] + row.lanes[Row::distortion] * squared; };
        return {{{wide, tall}}, angle, metal::float2x4(grown(wide), grown(tall)), metal::float2x4(moved(wide), moved(tall))};
    }

    auto lane(const uint index) const -> metal::float2x4 { return metal::float2x4(rows[0].lanes[index], rows[1].lanes[index]); }

    auto light() const -> float4 { return rows[0].lanes[Row::light]; }

    auto middle() const -> metal::float2x4 { return metal::float2x4(shift[0] * angle[0], shift[1] * angle[1]); }

    auto scales(const metal::float2x4 pupil) const -> metal::float2x4 { return size + scaled(dotted(pupil, pupil), lane(Row::spherical)) + scaled(dotted(pupil, angle), lane(Row::coma_growth)); }

    auto landed(const metal::float2x4 pupil) const -> metal::float2x4 {
        const metal::float2x4 scale = scales(pupil);
        const metal::float2x4 drawn = shift + scaled(dotted(pupil, pupil), lane(Row::coma)) + scaled(dotted(pupil, angle), lane(Row::astigmatism));
        return by_axis([&](const int axis) { return scale[axis] * pupil[axis] + drawn[axis] * angle[axis]; });
    }

    MEANING("How far a landing place moves along each axis with each axis of the pupil, those of the first axis before those of the second") auto spreading(const metal::float2x4 pupil) const
        -> metal::float4x4 {
        const metal::float2x4 scale = scales(pupil);
        const auto moved = [&](const int landing, const int entering) {
            const float4 grows = 2.0F * rows[uint(landing)].lanes[Row::spherical] * pupil[entering] + rows[uint(landing)].lanes[Row::coma_growth] * angle[entering];
            const float4 draws = 2.0F * rows[uint(landing)].lanes[Row::coma] * pupil[entering] + rows[uint(landing)].lanes[Row::astigmatism] * angle[entering];
            return (landing == entering ? scale[landing] : float4(0.0F)) + pupil[landing] * grows + angle[landing] * draws;
        };
        return {moved(0, 0), moved(0, 1), moved(1, 0), moved(1, 1)};
    }

    MEANING("Way back in the pupil from a place that missed, each axis by itself where a sum runs over the other") static auto returned(
        const metal::float4x4 slope, const metal::float2x4 missed, const float crossing) -> metal::float2x4 {
        const float4 step = safe_div(float4(1.0F), slope[0] * slope[3] - crossing * slope[1] * slope[2]);
        return scaled(step, metal::float2x4(slope[3] * missed[0] - crossing * slope[1] * missed[1], slope[0] * missed[1] - crossing * slope[2] * missed[0]));
    }
};

struct Lit_place {
    float4 light;
    metal::float2x4 grain MEANING("Part of the pupil along each axis whose light falls there");
};

struct Pupil_clip {
    metal::float2x4 height;
    metal::float2x4 slope;

    auto operator()(const metal::float2x4 pupil, const metal::float2x4 angle) const -> metal::float2x4 {
        return by_axis([&](const int axis) { return height[axis] * pupil[axis] + slope[axis] * angle[axis]; });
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
            const auto size_of = [&](const uint lane, const int way) { return metal::abs(ghost.rows[uint(way)].lanes[lane]); };
            const metal::float2x4 radius = by_axis([&](const int way) {
                const auto passed = [&](const uint lane, const float edge) { return safe_div(edge + leaning * size_of(lane + 1U, way), size_of(lane, way), float4(1.0F)); };
                return metal::min(metal::min(passed(Row::stop, opening), passed(Row::rim, 1.0F)), 1.0F);
            });
            const auto passes = [&](const int way) {
                const float angled = cylindrical() ? angle[way].x : metal::length(float2(angle[0].x, angle[1].x));
                const float2 rims = Clip_pair::remaining(ghost.rows[uint(way)].lanes[Row::rims], angled, 1.0F, spread);
                const float2 blades = Clip_pair::remaining(ghost.rows[uint(way)].lanes[Row::blades], angled, opening, spread);
                return metal::max(rims.x, blades.x) < metal::min(rims.y, blades.y);
            };
            const float4 widest = cylindrical() ? metal::min(metal::sqrt(dotted(radius, radius)), 1.0F) : radius[0];
            const metal::float2x4 landing = ghost.middle();
            const metal::float2x4 beside = by_axis([&](const int way) { return metal::max(metal::abs(point[way] - landing[way]) - pixel * half_size[way], 0.0F); });
            const metal::float2x4 reach = by_axis([&](const int way) {
                const float4 bend = widest * size_of(Row::spherical, way) + leaning * (size_of(Row::coma, way) + size_of(Row::coma_growth, way));
                return radius[way] * metal::abs(ghost.size[way]) + widest * (leaning * leaning * size_of(Row::astigmatism, way) + widest * bend) + metal::abs(ghost.shift[way]) * spread + 2.0F * pixel;
            });
            const bool4 met = cylindrical() ? beside[0] < reach[0] && beside[1] < reach[1] : dotted(beside, beside) < reach[0] * reach[0];
            return metal::insert_bits(held, uint(metal::any(ghost.light() > 0.0F && met) && passes(0) && (!cylindrical() || passes(1))), bit, 1U);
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
            constexpr uint taps = 8U;
            constexpr float sharp = 4.0F;
            const Ghost ghost = Ghost::of(table, index, angle, pixel);
            const metal::float2x4 middle = ghost.middle();
            const auto clip_at = [&](const uint lane, const float edge) { return Pupil_clip{(1.0F / edge) * ghost.lane(lane), (1.0F / edge) * ghost.lane(lane + 1U)}; };
            const Pupil_clip whole{metal::float2x4(float4(1.0F), float4(1.0F)), metal::float2x4(0.0F)};
            const Pupil_clip stop = clip_at(Row::stop, entrance);
            const Pupil_clip rim = clip_at(Row::rim, 1.0F);
            const auto bound_at = [&](const uint lane, const uint clip_index, const float edge) {
                const auto part = [&](const uint component) { return (1.0F / edge) * metal::float2x4(float4(ghost.rows[0].lanes[lane][component]), float4(ghost.rows[1].lanes[lane][component])); };
                return Pupil_clip{part(2U * clip_index), part(2U * clip_index + 1U)};
            };
            const auto returns = [&](const uint way) {
                const float4 blades = ghost.rows[way].lanes[Row::blades];
                return metal::any(blades.xy != blades.zw);
            };
            const uint crossings = returns(0U) || (cylindrical() && returns(1U)) ? 3U : 1U;

            // --- [OPENING]

            const auto admitted = [&](const metal::float2x4 pupil, const metal::float2x4 grain, const metal::float2x4 turning) {
                const auto softness = [&](const thread Pupil_clip& clip) {
                    const metal::float2x4 blur =
                        by_axis([&](const int way) { return metal::abs(clip.height[way]) * grain[way] + 2.0F * spread * metal::abs(clip.slope[way] - clip.height[way] * turning[way]); });
                    return metal::max(blur[0], blur[1]);
                };
                const auto inside = [&](const float edge, const float4 distance, const thread Pupil_clip& clip) {
                    return metal::saturate(0.5F + safe_div(edge - distance, softness(clip), metal::copysign(float4(1.0F), edge - distance)));
                };
                const auto disc = [&](const thread Pupil_clip& clip) {
                    const metal::float2x4 spot = clip(pupil, angle);
                    return inside(1.0F, metal::sqrt(dotted(spot, spot)), clip);
                };
                const auto glazed = [&](const uint crossing, const float4 held) { return metal::min(held, disc(crossing == 0U ? rim : bound_at(Row::rims, crossing - 1U, 1.0F))); };
                const auto opened = [&](const uint crossing, const float4 held) {
                    const Pupil_clip clip = crossing == 0U ? stop : bound_at(Row::blades, crossing - 1U, entrance);
                    const metal::float2x4 spot = clip(pupil, angle);
                    const float4 distance = lanes_of<4, float>([&](const int lane) { return outline(float2(spot[0][lane], spot[1][lane])).x; });
                    return metal::min(held, inside(1.0F, distance, clip) - metal::select(float4(0.0F), inside(obstruction, distance, clip), obstruction > 0.0F && clip.height[0] != 0.0F));
                };
                const auto passed = [&](const float4 entered) {
                    const metal::float2x4 spot = stop(pupil, angle);
                    const float4 grown = softness(stop);
                    const float4 through = lanes_of<4, float>([&](const int lane) { return glass(float2(iris.squeeze * spot[0][lane], spot[1][lane]), grown[lane]).a; });
                    return entered * through * fold(Steps<3U>(), float4(1.0F), glazed) * fold(Steps<3U>(crossings), float4(1.0F), opened);
                };
                const float4 entered = disc(whole);
                return metal::any(entered > 0.0F) ? passed(entered) : float4(0.0F);
            };

            // --- [PLACES]

            const float corner = iris.circumradius / metal::min(iris.squeeze, 1.0F);
            const auto ends = [&](const int way) {
                const auto narrowed = [&](const uint crossing, const metal::float2x4 held) {
                    const bool bladed = crossing < 3U;
                    const Pupil_clip clip = crossing == 0U ? stop : bladed ? bound_at(Row::blades, crossing - 1U, entrance) : bound_at(Row::rims, crossing - 3U, 1.0F);
                    const float4 reach = safe_div(float4(bladed ? corner : 1.0F), metal::abs(clip.height[way]), float4(2.0F));
                    const float4 from = -safe_div(clip.slope[way] * angle[way], clip.height[way]);
                    return metal::float2x4(metal::max(held[0], from - reach), metal::min(held[1], from + reach));
                };
                return fold(Steps<5U>(cylindrical() ? 5U : 0U), metal::float2x4(float4(-1.0F), float4(1.0F)), narrowed);
            };
            const metal::float2x4 across = ends(0);
            const metal::float2x4 down = ends(1);
            const metal::float2x4 center(0.5F * (across[0] + across[1]), 0.5F * (down[0] + down[1]));
            const metal::float2x4 span(0.5F * metal::max(across[1] - across[0], 0.0F), 0.5F * metal::max(down[1] - down[0], 0.0F));
            const metal::float2x4 image = by_axis([&](const int way) { return metal::abs(ghost.shift[way]) * spread + pixel; });
            const auto stays = [&](const int way) { return cylindrical() && metal::dot(metal::abs(ghost.size[way]) * span[way] / image[way], float4(0.25F)) < sharp; };
            const bool2 summed(stays(0), stays(1));
            const bool solved = !metal::any(summed);
            const uint2 count = metal::select(uint2(1U), uint2(taps), summed);
            const metal::float2x4 turning = by_axis([&](const int way) { return summed[way] ? float4(0.0F) : ghost.shift[way] / ghost.size[way]; });
            const auto bounded = [&](const metal::float2x4 pupil) {
                return cylindrical() ? by_axis([&](const int way) { return metal::clamp(pupil[way], center[way] - 1.25F * span[way], center[way] + 1.25F * span[way]); })
                                     : scaled(1.25F * metal::rsqrt(metal::max(dotted(pupil, pupil), 1.5625F)), pupil);
            };

            // --- [LIGHT]

            const auto even = [&](const metal::float2x4 missed, const metal::float4x4 slope) {
                const float4 narrow = pixel * (metal::abs(ghost.size[0]) + pixel);
                const float4 blur = ghost.shift[0] * spread;
                const float4 area = metal::max(metal::max(metal::abs(slope[0] * slope[3] - slope[1] * slope[2]), narrow), blur * blur);
                const float4 grain = pixel * metal::rsqrt(area);
                return Lit_place{metal::select(float4(0.0F), 1.0F / area, dotted(missed, missed) <= 4.0F * narrow), metal::float2x4(grain, grain)};
            };
            const auto uneven = [&](const metal::float2x4 missed, const metal::float4x4 slope) {
                const metal::float2x4 length = by_axis([&](const int way) { return metal::max(metal::abs(slope[3 * way]), image[way]); });
                const metal::float2x4 lit = by_axis([&](const int way) {
                    const float4 aside = missed[way] / image[way];
                    const float4 lamp_light = 1.5F * span[way] / float(taps) * metal::max(1.0F - aside * aside, 0.0F) / image[way];
                    return summed[way] ? lamp_light : metal::select(float4(0.0F), solved ? float4(1.0F) : 1.0F / length[way], metal::abs(aside) <= 1.0F);
                });
                const float4 least_area = 2.0F * metal::max(image[0] * metal::abs(ghost.size[1]), image[1] * metal::abs(ghost.size[0]));
                const float4 area = solved ? metal::max(metal::abs(slope[0] * slope[3] - slope[1] * slope[2]), least_area) : float4(1.0F);
                return Lit_place{lit[0] * lit[1] / area, by_axis([&](const int way) { return summed[way] ? 2.0F * span[way] / float(taps) : pixel / length[way]; })};
            };
            const auto sampled = [&](const uint tap, const float4 sum) {
                const float2 share = 2.0F * (float2(uint2(tap % count.x, tap / count.x)) + 0.5F) / float2(count) - 1.0F;
                const metal::float2x4 first = bounded(by_axis([&](const int way) { return summed[way] ? center[way] + share[way] * span[way] : (point[way] - middle[way]) / ghost.size[way]; }));
                const metal::float2x4 pupil = fold(Steps<4U>(metal::all(summed) ? 0U : 4U), first, [&](const uint, const metal::float2x4 held) {
                    const metal::float2x4 back = Ghost::returned(ghost.spreading(held), ghost.landed(held) - point, float(solved));
                    return bounded(by_axis([&](const int way) { return summed[way] ? held[way] : held[way] - back[way]; }));
                });
                const metal::float2x4 missed = ghost.landed(pupil) - point;
                const metal::float4x4 slope = ghost.spreading(pupil);
                const Lit_place lit = cylindrical() ? uneven(missed, slope) : even(missed, slope);
                return metal::any(lit.light > 0.0F) ? sum + lit.light * admitted(pupil, lit.grain, turning) : sum;
            };
            const float4 landing = fold(Steps<taps * taps>(count.x * count.y), float4(0.0F), sampled);
            return metal::any(landing > 0.0F) ? colors(ghost.light() * landing * arriving) : float3(0.0F);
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
    const Row row = traced_row(glass, position.y, int(position.x));
    each(Steps<uint(Row::count)>(), [&](const uint lane) { output.write(row.lanes[lane], uint2(position.x * uint(Row::count) + lane, position.y)); });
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
    const float2 at = part.placed(graphics::shading::sample_position(position));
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
    const float3 traced =
        (!is_function_constant_defined(reflections_stated) || reflections_stated) && lit && flare.reflected > 0.0F && lamp.radius > 0.0F && !metal::is_null_texture(table) ? reflected() : float3(0.0F);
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
    const float2 offset = part.placed(graphics::shading::sample_position(position)) - 0.5F * extent;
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
    output.write(read_or(before, position, float4(0.0F)) + shaft_light(shafts, graphics::shading::sample_position(position), part.side(), tap), position);
}
