#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "motif.h"
#include "yarn.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) material_embroidery {
    material_yarn yarn;
    material_weave_figure figure MEANING("Area the stitches cover");
    material_weave_figure cut MEANING("Holes cut through cloth and stitches, over the same ground");
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the stitches run in");
    float spacing PARAMETER(parameter_unit_meter, 0.00005F, 0.01F, "Distance from one thread to the next") USUAL(0.0002F, 0.0005F);
    float stitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Length of a stitch of a filled area, 0 for satin stitch from edge to edge") USUAL(0.003F, 0.004F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row of stitches over the one before, in stitches") USUAL(0.2F, 0.5F);
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height the threads stand at in the middle of the area, over the padding below") USUAL(0.0002F, 0.002F);
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Thickness a thread loses to its width") USUAL(0.2F, 0.6F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of where a thread ends, in spacings") USUAL(0.1F, 0.5F);
    uint32_t seed MEANING("Draw of the threads");
    STAGE
} material_embroidery;

typedef struct ROLE(finish, 0.3F) material_quilting {
    material_yarn yarn MEANING("Thread of the seams, a diameter of 0 for welded ones");
    simd_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between seams of each direction, 0 for a direction without") USUAL(0.02F, 0.15F);
    simd_float2 heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the seams run in");
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the padding between seams") USUAL(0.002F, 0.02F);
    float fullness PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Section of the padding, round at 2 and flat on top above it");
    float stitch PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance from one stitch to the next, 0 for a thread that never dives") USUAL(0.002F, 0.006F);
    float covering PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Share of that distance the thread lies on top") USUAL(0.6F, 0.9F);
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Thickness the thread loses to its width") USUAL(0.1F, 0.5F);
    float pucker PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the gathers each stitch draws up beside a seam") USUAL(0.0F, 0.0005F);
    float gather PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the seam those gathers reach") USUAL(0.001F, 0.01F);
    uint32_t seed MEANING("Draw of the thread");
    STAGE
#ifdef __METAL_VERSION__
    template <typename Finish>
    auto over(const Surface_state held, const Finish finish) const -> Surface_state;
#endif
} material_quilting;

#ifdef __METAL_VERSION__

struct Stitch {
    Dual<2> height;
    Dual<2> shown;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STITCH_PROFILE]

static inline auto sample_stitch(const Dual<2> along, const float length, const float covering, const float diameter, const float pixel) -> Stitch {
    const auto dived = [&]() -> Stitch {
        const float rate = 2.0F / (covering * length);
        const Dual<2> place = (along - (metal::floor(along.value / length) + 0.5F) * length) * rate;
        const Dual<2> dip = min(squared(place), 1.0F);
        const float blur = metal::max(0.5F * pixel * rate, 0x1p-12F);
        return {-squared(dip) * diameter, smoothstep(-blur, blur, 1.0F - abs(place))};
    };
    return length * covering > 0.0F ? dived() : Stitch{0.0F, float(length == 0.0F)};
}

// --- [EMBROIDERY]

inline auto material_embroidery::operator()(const Surface_state held) const -> Surface_state {
    constexpr float edge = 0.5F;
    const auto turn = rotation(heading);
    const float cell = figure.cell();
    const auto padded = [&](const Dual<2> ink) {
        const Dual<2> inside = saturate(ink / edge - 1.0F);
        return loft * sqrt(inside * (2.0F - inside));
    };
    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float pixel = metal::length(turn[0] * footprint);
        const float2 local = point * turn;
        const float first = metal::floor(local.y / spacing - 0.5F);
        const auto sewn = [&](const uint index) {
            const float row = first + float(index);
            const uint key = pcg(uint3(as_type<uint>(int(row)), seed, 1U)).x;
            const Yarn_irregularity wander = Yarn_irregularity::drawn(key, local.x / cell);
            const Dual<2> along(local.x, turn[0]);
            const Dual<2> shifted = along + unevenness * spacing * wander.at(along / cell, 0U);
            const float center = (row + 0.5F) * spacing;
            const Dual_vector<2, 2> site{{{shifted * turn[0].x + center * turn[1].x, shifted * turn[0].y + center * turn[1].y}}};
            const Dual<2> ink = composed<2>(figure.share(site.value()), site);
            const float reach = metal::max(pixel / cell, 0x1p-12F);
            const Dual<2> mask = smoothstep(edge - reach, edge + reach, ink);
            const Stitch lay = sample_stitch(along + stagger * row * stitch, stitch, 1.0F, yarn.diameter, pixel);
            const auto threaded = [&] {
                return yarn_section(yarn,
                    {.along = along,
                        .across = {local.y - center, turn[1]},
                        .heading = turn[0],
                        .lift = padded(ink) + lay.height,
                        .flatness = 1.0F - compression,
                        .radius = 0.5F * yarn.diameter,
                        .key = key},
                    footprint)
                    .covered(lay.shown * mask);
            };
            return mask.value * lay.shown.value > 0.0F ? threaded() : Yarn_section{};
        };
        const metal::array<Yarn_section, 2> sections{{sewn(0U), sewn(1U)}};
        return composite_yarn_sections(sections, [&](const uint index) { return shade_yarn_section(yarn, sections[index], float3(yarn.color), footprint); }, footprint);
    };
    const auto far = [&](const float width) {
        const float2 point = held.stock.point.xy;
        const Cloth_sample level = average_yarn_appearance(yarn, float3(yarn.color), turn[0], 0.0F, compression);
        const float packing = metal::saturate(average_yarn_width(yarn) * metal::rsqrt(1.0F - compression) / spacing);
        const Dual<2> ink = figure.share(point);
        const Dual<2> lift = padded(ink);
        return with<&Cloth_sample::height, &Cloth_sample::grade>(level, lift.value, lift.slope) * (packing * figure.inside(ink, width));
    };
    const Surface_state sewn = figure.drawn() ? sample_filtered_cloth<3U>(held.stock, spacing, near, far).bedded(held) : held;
    const auto pierced = [&] {
        const float width = held.stock.footprint();
        const float2 frayed = held.stock.point.xy + unevenness * spacing * Yarn_irregularity::drawn(seed, metal::dot(held.stock.point.xy, float2(1.0F, M_SQRT2_F)) / spacing).value.xy;
        const float span = metal::max(width / cut.cell(), 0x1p-12F);
        const Dual<2> ink = cut.share(frayed);
        const float open = metal::mix(metal::saturate(edge + (ink.value - edge) / span), cut.inside(ink, width).value, metal::smoothstep(0.5F, 1.0F, span));
        return sewn.with<&Surface_state::surface>(with<&metal_surface_properties::opacity>(sewn.surface, sewn.surface.opacity * (1.0F - open)));
    };
    return cut.drawn() ? pierced() : sewn;
}

// --- [QUILTING]

template <typename Finish>
inline auto material_quilting::over(const Surface_state held, const Finish finish) const -> Surface_state {
    struct Seam {
        Dual<2> cushion;
        Dual<2> gathers;
        Dual<2> holes;
    };

    const metal::array<Strand_guide, 2> seams{{straight_guide(held.site, heading.x), straight_guide(held.site, heading.y)}};
    const float radius = 0.5F * yarn.diameter;
    const Seam sewn_in = fold(Steps<2U>(), Seam{Dual<2>(metal::any(pitch > 0.0F) ? loft : 0.0F), {}, {}}, [&](const uint index, const Seam below) {
        const auto pressed = [&] {
            const Strand_guide seam = seams[index];
            const Dual<2> beside = abs(seam.across - metal::round(seam.across.value / pitch[index]) * pitch[index]);
            const Dual<2> middle = 1.0F - beside * (2.0F / pitch[index]);
            const auto gathered = [&] {
                const Dual<2> phase = seam.along / stitch;
                const float seen = noise_visibility(metal::length(phase.slope));
                const Dual<2> crest = cospi(phase * 2.0F) * seen + hidden(phase, 0.5F * math_tau * math_tau, seen);
                const Dual<2> distance = beside / gather;
                return crest * distance * exp(1.0F - distance) * pucker;
            };
            const auto pierced = [&] {
                const float end = 0.5F * stitch * (1.0F - covering);
                const Crease_profile hole{radius, stitch};
                return Crease_profile{radius, pitch[index]}(seam.across) * max(hole(seam.along - end), hole(seam.along + end));
            };
            return Seam{
                below.cushion * (1.0F - powr(max(middle, 0.0F), fullness)),
                below.gathers + (pucker * gather * stitch > 0.0F ? gathered() : Dual<2>()),
                radius * stitch * covering > 0.0F ? max(below.holes, pierced()) : below.holes
            };
        };
        return pitch[index] > 0.0F ? pressed() : below;
    });
    const Dual<2> drawn = sewn_in.holes * radius;
    const Dual<2> rise = sewn_in.cushion + sewn_in.gathers - drawn;
    const Dual<2> pulled = metric_relief(held.site, rise);
    const float strain = 1.0F - metal::rsqrt(1.0F + metal::length_squared(pulled.slope) + pulled.slope_variance());
    const Surface_state backing = finish(held.with<&Surface_state::wear>(metal::max3(held.wear, strain, sewn_in.holes.value)));
    const Surface_state padded =
        backing.raised(rise).with<&Surface_state::pores, &Surface_state::local_visibility>(max(backing.pores, sewn_in.holes), backing.local_visibility * (1.0F - fiber_horizon(drawn.value, radius)));

    const auto sewn = [&](const float2 point, const uint index, const metal::float2x2 footprint) {
        const auto turn = rotation(heading[index]);
        const float2 local = point * turn;
        const float seam = metal::round(local.y / pitch[index]);
        const Stitch lay = sample_stitch({local.x, turn[0]}, stitch, covering, yarn.diameter, metal::length(turn[0] * footprint));
        return lay.shown.value > 0.0F ? yarn_section(yarn,
                                            {.along = {local.x, turn[0]},
                                                .across = {local.y - seam * pitch[index], turn[1]},
                                                .heading = turn[0],
                                                .lift = lay.height,
                                                .flatness = 1.0F - compression,
                                                .radius = radius,
                                                .key = pcg(uint3(as_type<uint>(int(seam)), seed, index)).x},
                                            footprint)
                                            .covered(lay.shown)
                                      : Yarn_section{};
    };
    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const metal::array<Yarn_section, 2> sections{{pitch.x > 0.0F ? sewn(point, 0U, footprint) : Yarn_section{}, pitch.y > 0.0F ? sewn(point, 1U, footprint) : Yarn_section{}}};
        return composite_yarn_sections(sections, [&](const uint index) { return shade_yarn_section(yarn, sections[index], float3(yarn.color), footprint); }, footprint);
    };
    const auto far = [&](const float) {
        const float width = average_yarn_width(yarn) * metal::rsqrt(1.0F - compression);
        return fold(Steps<2U>(), Cloth_sample{}, [&](const uint index, const Cloth_sample below) {
            const auto crossed = [&] {
                const auto turn = rotation(heading[index]);
                const metal::float2x2 pixel(held.site.dx.xy, held.site.dy.xy);
                const Dual<2> inside = periodic_coverage({seams[index].across.value, turn[1]}, pitch[index], width, pixel);
                const Dual<2> exposed = stitch > 0.0F ? periodic_coverage({seams[index].along.value - 0.5F * stitch, turn[0]}, stitch, covering * stitch, pixel) : Dual<2>(1.0F);
                return below + average_yarn_appearance(yarn, float3(yarn.color), turn[0], 0.0F, compression) * (exposed * inside * (1.0F - below.area()));
            };
            return pitch[index] > 0.0F ? crossed() : below;
        });
    };
    return yarn.diameter > 0.0F ? sample_filtered_cloth<3U>(held.site, yarn.diameter, near, far).bedded(padded.with<&Surface_state::stock>(held.site)).template with<&Surface_state::stock>(held.stock)
                                : padded;
}

inline auto material_quilting::operator()(const Surface_state held) const -> Surface_state {
    return over(held, [](const Surface_state backing) { return backing; });
}

#endif
