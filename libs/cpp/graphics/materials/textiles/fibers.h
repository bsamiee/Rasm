#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) material_fiber {
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Diameter of a fiber, 0 for a solid strand, which keeps the surface it is laid on") USUAL(0.00001F, 0.00005F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness along a fiber: filament silk low, scaled wool high") USUAL(0.2F, 0.6F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Refractive index") USUAL(1.46F, 1.64F);
    float passing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light one layer of yarn lets through") USUAL(0.0F, 0.5F);
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Angle fibers of a bundle cross each other at, 0 for combed filament") USUAL(0.02F, 0.4F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between bundles of fibers") USUAL(0.02F, 0.2F);
    float relief PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a bundle over its width") USUAL(0.05F, 0.3F);
    float clumping PARAMETER(parameter_unit_one, 0.0F, 0.95F, "How far fibers cling together, dyes blending evenly and the outline a haze at 0, both parting into tufts near 1") USUAL(0.5F, 0.9F);
    float tuft PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Fibers side by side in a tuft that leaves the outline") USUAL(2.0F, 10.0F);
    float run PARAMETER(parameter_unit_one, 1.0F, 10000.0F, "Length a fiber or a tuft holds its course over, in its own widths") USUAL(20.0F, 200.0F);
    float roundness PARAMETER(parameter_unit_one, 0.05F, 1.0F, "How round a fiber shows between its neighbors, pressed filament low, a fiber alone 1") USUAL(0.3F, 0.8F);
    float flash PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light in its body a clear fiber turns back as a highlight in the color of its dye, which moves as you walk past")
        USUAL(0.0F, 0.4F);
#ifdef __METAL_VERSION__
    auto operator()(const Dual<2>& across, const Dual<2> along, const Dual<2> breadth, const uint element) const -> Strand_texture;
#endif
} material_fiber;

#ifdef __METAL_VERSION__

// --- [BUNDLES]

struct Fiber_cells {
    Dual<2> across;
    Dual<2> along;
    int2 count MEANING("Cells after which they come round, 0 where they never do");
};

struct Fiber_path {
    Dual<2> across;
    Dual<2> along;
    uint key;
    Dual<2> coherence = 1.0F;
    float2 round MEANING("Distances across and along the fibers after which their thread comes round to its start, 0 for one that never does") = 0.0F;

    auto cells(const Dual<2> breadth, const float length, const float lean = 0.0F) const -> Fiber_cells {
        constexpr float fewest = 8.0F;
        const float shift = (round.x + lean * round.y) / breadth.value;
        const float whole = metal::rint(shift);
        const float around = metal::abs(whole) < fewest ? 0.0F : whole;
        const Lattice_repeat run = Lattice_repeat::fitted(float2(round.y, 0.0F), float2(length));
        return {(across + lean * along) / breadth + safe_div(around - shift, round.y) * along, along / run.pitch.x, int2(int(metal::abs(around)), int(run.count.x))};
    }
};

struct Fiber_bundle {
    Dual<2> rise;
    float tone;
    float rank;
};

struct Fiber_course {
    Dual<2> rise;
    float tone;
    float dye;
    float drift;
    float variance;
};

// --- [CLOTH]

struct Cloth_layer {
    Surface_state state;
    Dual<2> opacity;
};

struct Cloth_sample {
    float3 color;
    float3 normal;
    float3 power;
    float cover;
    float height;
    float relief MEANING("Mean square of that height, which leaves the spread a texel hides once the mean is taken off");
    float passing;
    float2 edge;
    float2 grade;
    float2 hung MEANING("Meters its face lies beside the place that shows it, where it turns under the thread");
    float ior;
    float flash;
    float open;
    float lead;
    float solid MEANING("Share of that cover made of the substance the thread is laid on, whose color, index and passing stay out of the ones above");
    uint element;

    MEANING("Every amount it adds up over an area, of one sample or of several alike") template <typename Step, typename... Others>
    [[gnu::always_inline]] static auto stepped(const Step step, const Cloth_sample own, const Others... others) -> Cloth_sample {
        return by_reference([&]() __attribute__((always_inline)) -> Cloth_sample {
            return {
                .color = step(own.color, others.color...),
                .normal = step(own.normal, others.normal...),
                .power = step(own.power, others.power...),
                .cover = step(own.cover, others.cover...),
                .height = step(own.height, others.height...),
                .relief = step(own.relief, others.relief...),
                .passing = step(own.passing, others.passing...),
                .edge = step(own.edge, others.edge...),
                .grade = step(own.grade, others.grade...),
                .hung = step(own.hung, others.hung...),
                .ior = step(own.ior, others.ior...),
                .flash = step(own.flash, others.flash...),
                .open = step(own.open, others.open...),
                .lead = step(own.lead, others.lead...),
                .solid = step(own.solid, others.solid...),
                .element = own.element
            };
        });
    }

    friend auto operator+(const Cloth_sample& a, const Cloth_sample b) -> Cloth_sample {
        const Cloth_sample sum = stepped([](const auto held, const auto added) { return held + added; }, a, b);
        return with<&Cloth_sample::lead, &Cloth_sample::element>(sum, metal::max(a.lead, b.lead), b.lead > a.lead ? b.element : a.element);
    }

    friend auto operator*(const Cloth_sample& a, const Dual<2> share) -> Cloth_sample {
        const Cloth_sample scaled = stepped([&](const auto held) { return held * share.value; }, a);
        return with<&Cloth_sample::edge, &Cloth_sample::grade>(scaled, scaled.edge + a.cover * share.slope, scaled.grade + a.height * share.slope);
    }

    MEANING("Light between fibers after repeated reflections, with equal passage in and out of the hollow") auto sheltered(const float lost) const -> Cloth_sample {
        const float3 body = metal::saturate(color);
        const float kept = metal::max(1.0F - metal::max3(body.r, body.g, body.b) * lost, FLT_EPSILON);
        const float pass = metal::sqrt(metal::saturate((1.0F - lost) / kept));
        return with<&Cloth_sample::color, &Cloth_sample::open>(*this, body * (pass * kept / metal::max(1.0F - body * lost, FLT_EPSILON)), pass);
    }

    auto scattered(const Dual<2> draw) const -> Cloth_sample {
        const float spread = metal::sqrt(metal::fdim(cover * relief, height * height));
        const float delta = draw.value * spread;
        return with<&Cloth_sample::height, &Cloth_sample::grade, &Cloth_sample::relief>(*this, height + delta, grade + spread * draw.slope, relief + safe_div(delta * (2.0F * height + delta), cover));
    }

    static auto lying(const material_fiber& fiber, const float3 color, const float3 tangent, const float3 normal, const Dual<2> height, const float packing, const uint element) -> Cloth_sample {
        const float loose = metal::min(fiber.disorder * fiber.disorder, 1.0F);
        const float alpha = metal::clamp(fiber.roughness * fiber.roughness, graphics::shading::slimmest_fiber * graphics::shading::slimmest_fiber, 1.0F);
        const float slender = 1.0F - alpha * alpha;
        const float even = 1.0F - slender * loose / 3.0F;
        const float drawn_out = slender * (1.0F - loose);
        const float2 along = normal.z * tangent.xy - tangent.z * normal.xy;
        const float3 leaned(normal.xy * normal.xy, normal.x * normal.y);
        const float3 lobe = even * (leaned + normal.z * normal.z * float3(1.0F, 1.0F, 0.0F)) - drawn_out * float3(along * along, along.x * along.y);
        const auto lost = height.slope_covariance * (normal.z * normal.z);
        const float spun = float(fiber.diameter > 0.0F);
        const float3 packed = lobe * safe_div(packing * spun, metal::max(even - drawn_out * tangent.z * tangent.z, packing * (lobe.x + lobe.y)));
        return {
            .color = color * spun,
            .normal = normal,
            .power = leaned + float3(lost[0].x, lost[1].y, lost[0].y) + packed,
            .cover = 1.0F,
            .height = height.value,
            .relief = height.value * height.value + height.variance,
            .passing = fiber.passing * spun,
            .edge = 0.0F,
            .grade = height.slope,
            .hung = 0.0F,
            .ior = fiber.ior * spun,
            .flash = fiber.flash * spun,
            .open = 1.0F,
            .lead = 1.0F,
            .solid = 1.0F - spun,
            .element = element
        };
    }

    auto warped(const metal::float2x2 deformation, const float2 climb = float2(0.0F)) const -> Cloth_sample {
        const metal::float2x2 across = metal::transpose(deformation);
        const float2 flat = across * normal.xy;
        const float2 lift = climb * normal.z;
        const float3 facing(flat - lift, normal.z);
        const float scaled = safe_div(1.0F, metal::length(facing));
        const metal::float2x2 energy(power.x, power.z, power.z, power.y);
        const metal::float2x2 next = across * energy * deformation + Dual<2>::outer(lift, lift) - Dual<2>::outer(flat, lift) - Dual<2>::outer(lift, flat);
        return with<&Cloth_sample::normal, &Cloth_sample::power, &Cloth_sample::edge, &Cloth_sample::grade, &Cloth_sample::hung>(
            *this, facing * scaled, float3(next[0].x, next[1].y, next[0].y) * (scaled * scaled), across * edge, across * grade + cover * climb, across * hung);
    }

    auto area() const -> Dual<2> { return {cover, edge}; }

    auto resolved() const -> Cloth_sample {
        const float inverse = safe_div(1.0F, cover);
        const Cloth_sample mean = *this * inverse;
        return with<&Cloth_sample::edge, &Cloth_sample::grade>(mean, float2(0.0F), (grade - mean.height * edge) * inverse);
    }

    auto lean() const -> float2 { return normal_slope(normal); }

    MEANING("Tilted as its heights change, where it was summed from places that each gave a height alone") auto tilted() const -> Cloth_sample {
        const Cloth_sample mean = resolved();
        const Cloth_sample turned = mean.warped(metal::float2x2(1.0F), mean.grade);
        return with<&Cloth_sample::normal, &Cloth_sample::power>(*this, turned.normal * cover, turned.power * cover);
    }

    [[gnu::always_inline]] auto lit(const shading_surface_properties& beneath) const -> shading_surface_properties { return lit(beneath, lean()); }

    [[gnu::always_inline]] auto lit(const shading_surface_properties& beneath, const float2 shared) const -> shading_surface_properties {
        return by_reference([&]() __attribute__((always_inline)) -> shading_surface_properties {
            const Cloth_sample mean = resolved();
            const float2 own = lean();
            const float upright = safe_div(1.0F, mean.normal.z);
            const float3 turned = mean.power * upright * upright + float3(shared * (shared - 2.0F * own), shared.x * shared.y - shared.x * own.y - shared.y * own.x);
            const float3 hidden(metal::max(turned.xy, 0.0F), turned.z);
            const auto fibered = [&]() __attribute__((always_inline)) {
                const float share = safe_div(1.0F, 1.0F - mean.solid);
                const float total = hidden.x + hidden.y;
                const float rounding = float(CHAR_BIT) * FLT_EPSILON * (metal::length_squared(shared) + 1.0F);
                const auto highlight = material_highlight_resolved({}, total, total > rounding ? packed_float2(hidden.x - hidden.y, 2.0F * hidden.z) : packed_float2(0.0F));
                const float3 body = metal::saturate(mean.color * share);
                return with<&shading_surface_properties::base,
                    &shading_surface_properties::diffuse_roughness,
                    &shading_surface_properties::roughness,
                    &shading_surface_properties::anisotropy,
                    &shading_surface_properties::ior,
                    &shading_surface_properties::opacity,
                    &shading_surface_properties::thin_wall,
                    &shading_surface_properties::subsurface,
                    &shading_surface_properties::haze,
                    &shading_surface_properties::haze_roughness,
                    &shading_surface_properties::haze_anisotropy,
                    &shading_surface_properties::haze_within>(dielectric_surface(),
                    float4(body, 1.0F),
                    1.0F,
                    highlight.roughness,
                    float2(highlight.moment),
                    cover > 0.0F ? mean.ior * share : shading_surface_properties_dielectric.ior,
                    metal::saturate(cover),
                    float(mean.passing > 0.0F),
                    float4(body, mean.passing * share),
                    float4(float3(1.0F), mean.flash * share),
                    metal::min(M_SQRT2_F * highlight.roughness, 1.0F),
                    float2(highlight.moment),
                    float(mean.flash > 0.0F));
            };
            const auto drawn = [&]() __attribute__((always_inline)) {
                return with<&shading_surface_properties::opacity>(widened(beneath, metal::float2x2(hidden.x, hidden.z, hidden.z, hidden.y)), beneath.opacity * metal::saturate(cover));
            };
            return mean.solid <= 0.0F ? by_reference(fibered) : mean.solid >= 1.0F ? drawn() : phase_mixed(by_reference(fibered), drawn(), mean.solid);
        });
    }

    auto raised(const float level, const float beneath, const float2 slope) const -> Dual<2> { return {level, slope, metal::float2x2(0.0F), metal::max(relief + beneath - level * level, 0.0F)}; }

    MEANING("Lays the cloth down with its back at a depth below the plane its heights are taken from. Its caliper is one number everywhere, so a hole, a fold and a moth find the same sheet")
    [[gnu::always_inline]] auto
    over(const Surface_state& held, const float depth, const float caliper, const shading_surface_properties& surface) const -> Surface_state {
        return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
            const Cloth_sample layer = cover > 1.0F ? resolved() : *this;
            const float open_share = 1.0F - layer.cover;
            const Dual<2> rise = layer.raised(layer.height - depth * open_share, depth * depth * open_share, held.stock.differential(float3(layer.grade + depth * layer.edge, 0.0F)));
            const float visible = held.local_visibility * metal::saturate(safe_div(open, cover, 1.0F));
            const auto sheet = with<&shading_surface_properties::thickness>(surface, metal::max(surface.thickness, caliper));
            return held.raised(rise).with<&Surface_state::surface, &Surface_state::element, &Surface_state::local_visibility, &Surface_state::bed, &Surface_state::displacement>(
                sheet, element, visible, held.height, held.displacement + layer.hung * raster_plane(held.stock));
        });
    }

    [[gnu::always_inline]] auto over(const Surface_state& held, const float depth) const -> Surface_state { return over(held, depth, depth, warped(raster_plane(held.stock)).lit(held.surface)); }

    auto bedded(const Surface_state& ground) const -> Surface_state;
};

struct Crossed_sample {
    Cloth_sample first;
    Cloth_sample second;

    MEANING("The flash of one system as the color of its shine, as a surface holds two highlights in all and crossed systems take one each") [[gnu::always_inline]] static auto shining(
        const shading_surface_properties& surface) -> shading_surface_properties {
        return by_reference([&]() __attribute__((always_inline)) -> shading_surface_properties {
            const float3 flash = surface.base.rgb * (surface.base.a * surface.haze.a);
            const float3 shine = surface.specular.rgb * (surface.specular.a * shading_surface_index_reflect(surface.ior)) + flash;
            const float most = metal::max3(shine.x, shine.y, shine.z);
            const float amplitude = metal::sqrt(metal::min(most, 0.9F));
            return with<&shading_surface_properties::base,
                &shading_surface_properties::specular,
                &shading_surface_properties::ior,
                &shading_surface_properties::roughness,
                &shading_surface_properties::haze>(surface,
                float4(surface.base.rgb * (1.0F - surface.haze.a), surface.base.a),
                float4(safe_div(shine, float3(most)), 1.0F),
                (1.0F + amplitude) / (1.0F - amplitude),
                mixed_roughness(surface.roughness, surface.haze_roughness, safe_div(metal::max3(flash.x, flash.y, flash.z), most)),
                shading_surface_properties_dielectric.haze);
        });
    }

    [[gnu::always_inline]] friend auto operator+(const Crossed_sample& a, const Crossed_sample& b) -> Crossed_sample { return {a.first + b.first, a.second + b.second}; }

    [[gnu::always_inline]] friend auto operator*(const Crossed_sample& a, const Dual<2> weight) -> Crossed_sample { return {a.first * weight, a.second * weight}; }

    auto scattered(const Dual<2> draw) const -> Crossed_sample { return {first.scattered(draw), second.scattered(draw)}; }

    [[gnu::always_inline]] auto tilted() const -> Crossed_sample { return {first.tilted(), second.tilted()}; }

    MEANING("As one system lies down. A caliper of 0 is a cloth bound in resin, which has no openings") [[gnu::always_inline]] auto over(
        const Surface_state& held, const float depth, const float caliper) const -> Surface_state {
        return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
            const Cloth_sample whole = first + second;
            const metal::float2x2 plane = raster_plane(held.stock);
            const Cloth_sample seen = whole.warped(plane);
            const auto optics = seen.lit(held.surface);
            const auto crossed = [&]() __attribute__((always_inline)) {
                const bool flashing = caliper > 0.0F && metal::min(first.flash, second.flash) > 0.0F;
                const auto one = [&](const Cloth_sample system) __attribute__((always_inline)) {
                    const auto own = with<&shading_surface_properties::opacity>(system.warped(plane).lit(held.surface, seen.lean()), 1.0F);
                    return flashing ? shining(own) : own;
                };
                return with<&shading_surface_properties::opacity>(phase_mixed(one(first), one(second), second.cover / whole.cover), optics.opacity);
            };
            return (caliper > 0.0F ? whole : whole.resolved()).over(held, depth, caliper, metal::min(first.cover, second.cover) > 0.0F ? crossed() : optics);
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTLINES]

static inline auto strand_width(const Dual<2> distance, const metal::float2x2 footprint) -> Dual<2> {
    const float2 span = distance.slope * footprint;
    return {metal::length(span), distance.curvature * (footprint * safe_normalize(span))};
}

static inline auto fiber_edge_radius(const Dual<2> width) -> Dual<2> { return sqrt(1.0F - (8.0F / 9.0F) * saturate(width)); }

// --- [FIBERS]

static inline auto sample_resolved_fibers(const material_fiber fiber, const Fiber_path& section, const Dual<2> width) -> Fiber_bundle {
    const float bend = fiber.disorder / Strand_sway::steepness;
    const Dual<2> rim = fiber_edge_radius(max(2.0F * width, FLT_EPSILON));
    return fold(Steps<2U>(), Fiber_bundle{}, [&](const uint layer, const Fiber_bundle held) {
        const Fiber_cells cells = section.cells(fiber.diameter, fiber.run * fiber.diameter, fiber.disorder * (1.0F - 2.0F * float(layer)));
        const Strand_sway sway = Strand_sway::drawn(section.key + layer, cells.along.value, cells.count.y);
        const Dual<2> place = cells.across + bend * fiber.run * sway.at(cells.along, 0U);
        const float whole = metal::floor(place.value);
        const Dual<2> local = 2.0F * (place - whole) - 1.0F;
        const auto draw = [&](const float cell) { return unit_draws(section.key, as_type<uint>(wrapped_index(int(cell), cells.count.x)), layer, 5U).xyz; };
        const float3 here = draw(whole);
        const Dual<2> gap = 1.0F - abs(local);
        const Dual<2> blend = gap.value < width.value ? smoothstep(0.0F, 1.0F, 0.5F - 0.5F * gap / width) : Dual<2>();
        const float3 next = blend.value > 0.0F ? draw(whole + metal::sign(local.value)) : here;
        const Dual<2> dome = sqrt(1.0F - squared(local * rim));
        const Dual<2> rise = fiber.diameter * (0.5F * fiber.roundness * dome + mix(here.x, next.x, blend));
        const float2 color = metal::mix(here.yz, next.yz, blend.value);
        return rise.value > held.rise.value ? Fiber_bundle{rise, 2.0F * color.x - 1.0F, color.y} : held;
    });
}

static inline auto sample_fiber_bundles(const material_fiber fiber, const Fiber_path& section, const Dual<2> tuft, const metal::float2x2 footprint, const float end_face) -> Fiber_course {
    constexpr uint neighbors = 7U;
    const Dual<2> pitch = fiber.diameter * tuft;
    const float run = fiber.diameter * fiber.run;
    const Dual<2> bend = min(0.5F, fiber.disorder * run / (pitch * Strand_sway::steepness));
    const Fiber_cells cells = section.cells(pitch, run);
    const float first = metal::floor(cells.across.value) - float(neighbors / 2U);
    const Dual<2> height = fiber.relief * pitch;
    const Dual<2> spread = 0.5F * fiber.clumping / sqrt(tuft);
    const float2 cohesion = metal::sqrt(float2(1.0F - end_face, end_face));
    const auto at = placed(float2(0.0F), footprint);
    return fold(Steps<neighbors>(), Fiber_course{}, [&](const uint index, const Fiber_course held) {
        const float number = first + float(index);
        const uint4 key = pcg(uint4(section.key, as_type<uint>(wrapped_index(int(number), cells.count.x)), 0U, 6U));
        const float4 draw = unit_draws(key);
        const Strand_sway curl = Strand_sway::drawn(key.y, cells.along.value + draw.z, cells.count.y);
        const Dual<2> width = 0.5F + 0.5F * draw.x + 0.5F * spread * curl.at(cells.along, 2U);
        const Dual<2> center = number + 0.5F + 0.5F * (draw.y - 0.5F) + bend * curl.at(cells.along, 0U);
        const Dual<2> offset = (cells.across - center) / width;
        const auto traced = [&]() -> Fiber_course {
            const Dual<2> profile = at.averaged(Sampled_section{Crease_profile{1.0F}}, offset);
            const float shade = M_SQRT1_2_F * (metal::sqrt(3.0F) * (2.0F * draw.w - 1.0F) + curl.value.y);
            const float dye = metal::dot(cohesion, float2(normal_quantile(unit_draws(pcg(key)).x), curl.value.w));
            const float drift = bend.value * pitch.value * curl.slope.x / run;
            return {held.rise + height * profile, held.tone + profile.value * shade, held.dye + profile.value * dye, held.drift + profile.value * drift, held.variance + profile.value * profile.value};
        };
        return metal::abs(offset.value) < 1.0F + 1.5F * metal::length(offset.slope * footprint) ? traced() : held;
    });
}

// --- [COURSES]

[[gnu::always_inline]] static inline auto sample_fiber_course(
    const material_fiber fiber, const Fiber_path& fibers, const Dual<2> breadth, const Dual<2> tuft, const Dual<2> squeezed, const metal::float2x2 footprint, const float end_face) -> Fiber_course {
    return by_reference([&]() __attribute__((always_inline)) -> Fiber_course {
        constexpr uint most = 4U;
        constexpr float growth = 4.0F;
        const Dual<2> span = max(squeezed / tuft, strand_width(fibers.along, footprint) / (fiber.run * fiber.diameter));
        const Dual<2> seen = frequency_clamp(span / 1.5F);
        const Dual<2> gathered = -expm1(log1p(-fiber.clumping) * tuft);
        const Dual<2> distinct = gathered * seen;
        const Fiber_course courses = distinct.value > 0.0F ? sample_fiber_bundles(fiber, fibers, tuft, footprint, end_face) : Fiber_course{};
        const Dual<2> octaves = min(log(max(breadth / fiber.diameter, 1.0F)) / metal::log(growth), float(most));
        const float power_share = 1.0F / metal::max(octaves.value, 1.0F);
        const Fiber_bundle broad = fold(Steps<most>(metal::ceil(octaves.value)), Fiber_bundle{}, [&](const uint octave, const Fiber_bundle held) {
            const float wide = metal::powr(growth, float(octave + 1U));
            const auto drawn = [&]() -> Fiber_bundle {
                const float lean = fiber.disorder * (1.0F - 2.0F * float(octave & 1U));
                const float size = wide * fiber.diameter;
                const Fiber_cells cells = fibers.cells(size, fiber.run * size, lean);
                const auto at = placed(Dual_vector<2, 2>{{{cells.across, cells.along}}}, footprint).tiled(cells.count);
                const Dual<2> noise = gradient_noise(fibers.key + octave)(at);
                const Dual<2> weight = saturate(octaves - float(octave)) * frequency_clamp(squeezed / (2.0F * wide));
                return {
                    held.rise + weight * noise * (fiber.relief / noise_reach * size),
                    held.tone + metal::sqrt(power_share) * weight.value * noise.value,
                    held.rank + weight.value * weight.value * power_share * (1.0F - noise.variance)
                };
            };
            return squeezed.value < 2.0F * wide ? drawn() : held;
        });
        const float diffuse = 1.0F - distinct.value;
        const float slope = fiber.relief * gathered.value;
        const float power = Strand_section{}.whole().y * (2.0F * M_LN2_F) * slope * slope;
        const float rate = Strand_sway::steepness / fiber.run;
        const float sway = metal::min(fiber.disorder, 0.5F * rate * tuft.value);
        const float swell = 0.25F * rate * fiber.clumping * metal::sqrt(tuft.value);
        const Dual<2> lost = unresolved_slopes(fibers.across, power, seen.value) + unresolved_slopes(fibers.along, power * (sway * sway + swell * swell / 3.0F), seen.value);
        return {
            mix(broad.rise, courses.rise, distinct) + lost,
            metal::mix(broad.tone, courses.tone, distinct.value),
            metal::mix(broad.tone, courses.dye, distinct.value),
            distinct.value * courses.drift,
            diffuse * diffuse * broad.rank + distinct.value * distinct.value * courses.variance
        };
    });
}

inline auto material_fiber::operator()(const Dual<2>& across, const Dual<2> along, const Dual<2> breadth, const uint element) const -> Strand_texture {
    const auto resolved = [&]() -> Strand_texture {
        const Fiber_path path{across, along, element};
        const Dual<2> count = min(tuft, max(1.0F, breadth / diameter));
        const metal::float2x2 pixel(1.0F);
        const Dual<2> width = strand_width(across, pixel) / diameter;
        const Fiber_course course = sample_fiber_course(*this, path, breadth, count, width, pixel, 0.0F);
        const Dual<2> seen = frequency_clamp(max(width, strand_width(along, pixel) / (diameter * run)));
        const Fiber_bundle fine = seen.value > 0.0F ? sample_resolved_fibers(*this, path, width) : Fiber_bundle{};
        const Dual<2> rise = course.rise + seen * fine.rise;
        const auto lost = rise.slope_covariance;
        const float power = course.variance + seen.value * seen.value / 3.0F;
        const float tone = mottle * (course.tone + seen.value * fine.tone - 0.5F * mottle * power);
        return {rise, float3(lost[0].x, lost[1].y, lost[0].y), tone, course.drift};
    };
    return diameter * run > 0.0F ? resolved() : Strand_texture{};
}

// --- [COMPOSITING]

static inline auto plane_field(const Surface_location& at, const Dual<2> field) -> Dual<2> { return {field.value, raster_plane(at) * metric_relief(at, field).slope}; }

[[gnu::always_inline]] inline auto Cloth_sample::bedded(const Surface_state& ground) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const float share = metal::saturate(cover);
        const Cloth_sample layer = cover > 1.0F ? resolved() : *this;
        const auto surface = phase_mixed(ground.surface, with<&shading_surface_properties::opacity>(warped(raster_plane(ground.stock)).lit(ground.surface), 1.0F), share);
        const Dual<2> rise = layer.raised(layer.height, 0.0F, ground.stock.differential(float3(layer.grade, 0.0F)));
        return ground.raised(rise).with<&Surface_state::surface, &Surface_state::element, &Surface_state::local_visibility, &Surface_state::displacement>(
            surface, share > 0.5F ? element : ground.element, ground.local_visibility * metal::saturate(1.0F - share + layer.open), ground.displacement + layer.hung * raster_plane(ground.stock));
    });
}

// --- [SHELTER]

static inline auto fiber_horizon(const float gap, const float aperture) -> float { return safe_div(gap * gap, aperture * aperture + gap * gap); }

// --- [FILTERING]

template <uint Finest, typename Near, typename Far>
[[gnu::always_inline]] static inline auto sample_filtered_cloth(
    const Surface_location at, const float feature, const uint seed, const Near near, const Far far, const Dual<2> unresolved = 0.0F, const float aperture = 0.0F) -> decltype(far(0.0F)) {
    return by_reference([&]() __attribute__((always_inline)) -> decltype(far(0.0F)) {
        constexpr float resolved = 0.4F;
        const float width = at.footprint();
        const float2 lengths(metal::length(at.dx), metal::length(at.dy));
        const float2 wanted = lengths / metal::max(resolved * feature, FLT_MIN);
        const float2 samples = metal::max(wanted, safe_div(2.0F * lengths, float2(aperture)));
        const uint2 sides = uint2(metal::clamp(metal::ceil(samples), 1.0F, float(Finest)));
        const uint count = sides.x * sides.y;
        const float filtered = feature > 0.0F ? metal::smoothstep(0.7F, 1.0F, metal::max(wanted.x, wanted.y) / float(Finest)) : 1.0F;
        const Dual<2> distance = mix(filtered, 1.0F, unresolved);
        const auto close = [&]() __attribute__((always_inline)) {
            const metal::float2x2 footprint(at.dx.xy / float(sides.x), at.dy.xy / float(sides.y));
            return fold(Steps<Finest * Finest>(count), decltype(far(0.0F)){}, [&](const uint tap, const decltype(far(0.0F))& sum) __attribute__((always_inline)) {
                const float2 shift = (float2(tap % sides.x, tap / sides.x) + 0.5F) / float2(sides) - 0.5F;
                return sum + near(at.point.xy + at.dx.xy * shift.x + at.dy.xy * shift.y, footprint);
            }) * ((1.0F - distance) / float(count));
        };
        const auto seen = distance.value < 1.0F ? close() : decltype(far(0.0F)){};
        const auto distant = [&]() __attribute__((always_inline)) {
            const Dual<2> draw = grain_deviation(at, feature, 0.0F, 0.0F, seed);
            return seen + far(width).scattered(plane_field(at, draw)) * distance;
        };
        return distance.value > 0.0F ? distant() : seen;
    });
}

MEANING("Mean over a pixel of a cloth whose drawing repeats, from places spread over the pixel and over that repeat alike. Tap takes the step to one in meters from the middle of the pixel, point is "
        "that middle in the frame of the repeat, 0 along an axis without one") template <uint Taps, typename Tap>
[[gnu::always_inline]] static inline auto sample_repeating_cloth(const Dual_vector<2, 2> point, const float2 repeats, const metal::float2x2 pixel, const Tap tap) {
    const metal::float2x2 change = metal::transpose(metal::float2x2(point[0].slope, point[1].slope));
    const metal::float2x2 inverse = metal::abs(metal::determinant(change)) > FLT_MIN ? inverted(change) : metal::float2x2(0.0F);
    const metal::float2x2 reach = change * pixel;
    const float2 span = metal::abs(reach[0]) + metal::abs(reach[1]);
    const float2 center = point.value();
    return fold(Steps<Taps>(), decltype(tap(center)){}, [&](const uint index, const auto& sum) __attribute__((always_inline)) {
        const float2 share = fibonacci_point(index, Taps, float2(0.5F)).square.yx;
        const float2 phase = repeats * share;
        const float2 whole = phase + repeats * metal::rint(safe_div(center + span * (share.yx - 0.5F) - phase, repeats));
        const float2 step = metal::select(span * (share - 0.5F), whole - center, repeats > 0.0F && span >= repeats);
        return sum + tap(inverse * step) * Dual<2>(1.0F / float(Taps), (12.0F / float(Taps)) * safe_div(step, span * span) * change);
    }).tilted();
}

// --- [LOOSE_FIBERS]

[[gnu::always_inline]] static inline auto laid_fibers(
    const Surface_state& held, const Strand_sample& sample, const material_fiber fiber, const float3 color, const float2 tangent, const float open, const float2 inclination = 0.0F) -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const float cover = sample.coverage();
        const Strand_texture detail = sample.texture;
        const Dual<2> rise = sample.height + detail.rise.field();
        const float2 grade = metric_relief(held.stock, rise).slope + inclination;
        const float2 way = tangent + safe_div(detail.drift, cover) * float2(-tangent.y, tangent.x);
        const float3 heading = safe_normalize(float3(way, metal::dot(way, grade)));
        const float3 facing = metal::normalize(float3(-grade, 1.0F));
        const float tone = safe_div(detail.tone, cover);
        const Cloth_sample laid = Cloth_sample::lying(fiber, color * metal::exp(tone), heading, facing, 0.0F, 0.5F * fiber.roundness * fiber.roundness, sample.element);
        const auto surface = phase_mixed(held.surface, laid.lit(held.surface), cover);
        return held.raised(rise + unresolved_slopes(detail.spread)).with<&Surface_state::surface, &Surface_state::local_visibility>(surface, held.local_visibility * metal::mix(1.0F, open, cover));
    });
}

#endif
