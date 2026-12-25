#pragma once

#include "figure.h"
#include "yarn.h"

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
} material_quilting;

#ifdef __METAL_VERSION__

struct Stitch {
    float height;
    float climb;
    float shown;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto stitched(const float along, const float length, const float covering, const float diameter) -> Stitch {
    const auto dived = [&]() -> Stitch {
        const float place = 2.0F * (metal::fract(along / length) - 0.5F) / covering;
        const float dip = place * place;
        return {-dip * dip * diameter, -8.0F * dip * place * diameter / (covering * length), float(dip < 1.0F)};
    };
    return length > 0.0F ? dived() : Stitch{0.0F, 0.0F, 1.0F};
}

inline auto material_embroidery::operator()(const Surface_state held) const -> Surface_state {
    constexpr float edge = 0.5F;
    const auto turn = rotation(heading);
    const float cell = figure.cell();
    const auto drawn = [&](const float2 local) { return figure.share(turn * local); };
    const auto padded = [&](const float2 local) {
        const float inside = metal::saturate(drawn(local) / edge - 1.0F);
        return loft * metal::sqrt(inside * (2.0F - inside));
    };
    const auto near = [&](const float2 point, const float pixel) {
        const float2 local = point * turn;
        const float first = metal::floor(local.y / spacing - 0.5F);
        const auto sewn = [&](const uint index) {
            const float row = first + float(index);
            const uint key = pcg(uint3(as_type<uint>(int(row)), seed, 1U)).x;
            const float2 center(local.x + unevenness * spacing * Yarn_irregularity::drawn(key, local.x / cell).value.x, (row + 0.5F) * spacing);
            const float2 nudge(0.25F * cell, 0.0F);
            const float climb = (padded(center + nudge) - padded(center - nudge)) / (2.0F * nudge.x);
            const Stitch lay = stitched(local.x + stagger * row * stitch, stitch, 1.0F, yarn.diameter);
            const Yarn_section section = yarn_section(yarn,
                {.along = local.x,
                    .offset = float2(0.0F, local.y - center.y),
                    .heading = turn[0],
                    .lift = padded(center) + lay.height,
                    .climb = climb + lay.climb,
                    .flatness = 1.0F - compression,
                    .radius = 0.5F * yarn.diameter,
                    .key = key},
                pixel);
            return with<&Yarn_section::cover>(section, section.cover * metal::smoothstep(edge - pixel / cell, edge + pixel / cell, drawn(center)));
        };
        const metal::array<Yarn_section, 2> sections{{sewn(0U), sewn(1U)}};
        return yarn_layered(sections, [&](const uint index) { return yarn_shaded(yarn, sections[index], float3(yarn.color), pixel); });
    };
    const auto far = [&](const float width) {
        const float2 point = held.stock.point.xy;
        const Cloth_sample level = yarn_averaged(yarn, float3(yarn.color), turn[0], 0.0F, compression);
        return with<&Cloth_sample::height>(level, padded(point * turn)) * figure.inside(point, width);
    };
    const Surface_state sewn = figure.drawn() ? cloth_sampled<3U>(held.stock, spacing, near, far).bedded(held) : held;
    const auto pierced = [&] {
        const float width = held.stock.footprint();
        const float2 frayed = held.stock.point.xy + unevenness * spacing * Yarn_irregularity::drawn(seed, metal::dot(held.stock.point.xy, float2(1.0F, M_SQRT2_F)) / spacing).value.xy;
        const float open = metal::mix(metal::saturate(edge + (cut.share(frayed) - edge) * cut.cell() / width), cut.inside(frayed, width), metal::smoothstep(0.5F, 1.0F, width / cut.cell()));
        return sewn.with<&Surface_state::surface>(with<&metal_surface_properties::opacity>(sewn.surface, sewn.surface.opacity * (1.0F - open)));
    };
    return cut.drawn() ? pierced() : sewn;
}

inline auto material_quilting::operator()(const Surface_state held) const -> Surface_state {
    const metal::array<Strand_guide, 2> seams{{straight_guide(held.site, heading.x), straight_guide(held.site, heading.y)}};
    const bool gathered = pucker * gather * stitch > 0.0F;
    const Dual<2> cushion = fold(Steps<2U>(), Dual<2>(loft), [&](const uint index, const Dual<2> below) {
        const auto pressed = [&] {
            const Dual<2> middle = abs(seams[index].across - (metal::floor(seams[index].across.value / pitch[index]) + 0.5F) * pitch[index]) * (2.0F / pitch[index]);
            return below * (1.0F - powr(middle, fullness));
        };
        return pitch[index] > 0.0F ? pressed() : below;
    });
    const Dual<2> raised = fold(Steps<2U>(gathered ? 2U : 0U), cushion, [&](const uint index, const Dual<2> below) {
        const auto drawn_up = [&] {
            const Dual<2> beside = abs(seams[index].across - metal::round(seams[index].across.value / pitch[index]) * pitch[index]) * (1.0F / gather);
            const float phase = math_tau * metal::fract(seams[index].along.value / stitch);
            return below + seams[index].along.mapped(metal::cos(phase), -metal::sin(phase) * math_tau / stitch) * beside * exp(1.0F - beside) * pucker;
        };
        return pitch[index] > 0.0F ? drawn_up() : below;
    });
    const Surface_state padded = held.raised(raised);

    const auto sewn = [&](const float2 point, const uint index, const float pixel) {
        const auto turn = rotation(heading[index]);
        const float2 local = point * turn;
        const float seam = metal::round(local.y / pitch[index]);
        const Stitch lay = stitched(local.x, stitch, covering, yarn.diameter);
        const Yarn_section section = yarn_section(yarn,
            {.along = local.x,
                .offset = float2(0.0F, local.y - seam * pitch[index]),
                .heading = turn[0],
                .lift = lay.height,
                .climb = lay.climb,
                .flatness = 1.0F - compression,
                .radius = 0.5F * yarn.diameter,
                .key = pcg(uint3(as_type<uint>(int(seam)), seed, index)).x},
            pixel);
        return with<&Yarn_section::cover>(section, section.cover * lay.shown);
    };
    const auto near = [&](const float2 point, const float pixel) {
        const metal::array<Yarn_section, 2> sections{{pitch.x > 0.0F ? sewn(point, 0U, pixel) : Yarn_section{}, pitch.y > 0.0F ? sewn(point, 1U, pixel) : Yarn_section{}}};
        return yarn_layered(sections, [&](const uint index) { return yarn_shaded(yarn, sections[index], float3(yarn.color), pixel); });
    };
    const auto far = [&](const float width) {
        const float2 reach = 0.5F * float2(width, yarn.diameter * metal::rsqrt(1.0F - compression));
        return fold(Steps<2U>(), Cloth_sample{}, [&](const uint index, const Cloth_sample below) {
            const auto crossed = [&] {
                const float across = metal::abs(seams[index].across.value - metal::round(seams[index].across.value / pitch[index]) * pitch[index]);
                const float inside = metal::max(metal::min(across + reach.x, reach.y) - metal::max(across - reach.x, -reach.y), 0.0F);
                return below + yarn_averaged(yarn, float3(yarn.color), bearing(heading[index]), 0.0F, compression) * (covering * inside / width * (1.0F - below.cover));
            };
            return pitch[index] > 0.0F ? crossed() : below;
        });
    };
    return yarn.diameter > 0.0F ? cloth_sampled<3U>(held.site, yarn.diameter, near, far).bedded(padded.with<&Surface_state::stock>(held.site)).with<&Surface_state::stock>(held.stock) : padded;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_embroidery material_embroidery_satin_stitch = {
    .yarn = {.color = {0.62F, 0.05F, 0.04F}, .fiber = material_fiber_polyester, .diameter = 0.00023F, .plies = 2U, .ply_press = 0.35F, .ply_twist = -300.0F, .reach = 0.012F, .drift = 5.3F, .shade = 0.02F, .wander = 0.02F, .twist = 450.0F, .unevenness = 0.02F},
    .figure = {.rows = {0xE0000FF0U, 0x70000FF0U, 0x3C0007F8U, 0xE0001FCU, 0x78001FFU, 0x1C003FFU, 0xE003FFU, 0x7003FFU, 0x3801FFU, 0x1C00E7U, 0xE0007U, 0xF0003U, 0x70000U, 0x78000U, 0x40038000U, 0xE003C000U, 0xF003C000U, 0xF001C000U, 0xF8E1E000U, 0xFBF0E000U, 0xFFE8F000U, 0xFFDC7000U, 0xFFBC3800U, 0xFF7C1C00U, 0xFEF80E00U, 0x1DF80700U, 0x3F00380U, 0xE3FC01E0U, 0xE3FF0070U, 0xD9FF803CU, 0xB9FFC00EU, 0x79FF8007U}, .extent = {0.05F, 0.05F}},
    .heading = 0.7854F,
    .spacing = 0.0004F,
    .loft = 0.0006F,
    .compression = 0.45F,
    .unevenness = 0.3F,
    .seed = 2U
};

PRESET material_embroidery material_embroidery_lace MEANING("Solid figures of lace, over material_knit_net") = {
    .yarn = {.color = {0.76F, 0.73F, 0.66F}, .fiber = material_fiber_cotton, .diameter = 0.0002F, .plies = 2U, .ply_press = 0.35F, .ply_twist = -300.0F, .reach = 0.012F, .drift = 5.3F, .shade = 0.02F, .wander = 0.05F, .twist = 450.0F, .unevenness = 0.05F, .looseness = 0.1F},
    .figure = {.rows = {0xE0000FF0U, 0x70000FF0U, 0x3C0007F8U, 0xE0001FCU, 0x78001FFU, 0x1C003FFU, 0xE003FFU, 0x7003FFU, 0x3801FFU, 0x1C00E7U, 0xE0007U, 0xF0003U, 0x70000U, 0x78000U, 0x40038000U, 0xE003C000U, 0xF003C000U, 0xF001C000U, 0xF8E1E000U, 0xFBF0E000U, 0xFFE8F000U, 0xFFDC7000U, 0xFFBC3800U, 0xFF7C1C00U, 0xFEF80E00U, 0x1DF80700U, 0x3F00380U, 0xE3FC01E0U, 0xE3FF0070U, 0xD9FF803CU, 0xB9FFC00EU, 0x79FF8007U}, .extent = {0.06F, 0.06F}},
    .spacing = 0.00024F,
    .stitch = 0.002F,
    .stagger = 0.5F,
    .loft = 0.0001F,
    .compression = 0.2F,
    .unevenness = 0.4F,
    .seed = 4U
};

PRESET material_embroidery material_embroidery_eyelet MEANING("Eyelets cut through a plain cloth and overcast, over material_weave_poplin") = {
    .yarn = {.color = {0.8F, 0.79F, 0.79F}, .fiber = material_fiber_cotton, .diameter = 0.0002F, .plies = 2U, .ply_press = 0.35F, .ply_twist = -300.0F, .reach = 0.012F, .drift = 5.3F, .shade = 0.02F, .wander = 0.05F, .twist = 450.0F, .unevenness = 0.05F, .looseness = 0.1F},
    .figure = {.rows = {0x1CU, 0x1EU, 0xFU, 0xFU, 0x3U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0xE0000000U, 0xF0000000U, 0x78000000U, 0x38000000U, 0x1DF00000U, 0x1FFC0000U, 0x1F1C0000U, 0x3E0E0000U, 0x7C060000U, 0xFC060000U, 0xEE060000U, 0xE0E0000U, 0x879C0000U, 0xF3FE0000U, 0xF9FF8000U, 0xFC7FC000U, 0x3CF1E000U, 0x1CE0E000U, 0x1EC06000U}, .extent = {0.03F, 0.03F}},
    .cut = {.rows = {0x3U, 0x1U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x80000000U, 0xC0000000U, 0xE0000000U, 0xE0000000U, 0xE0E00000U, 0xC1F00000U, 0x83F80000U, 0x3F80000U, 0x1F80000U, 0x1F00000U, 0x600000U, 0x0U, 0x0U, 0x0U, 0xC00E0000U, 0xE01F0000U, 0xE03F8000U}, .extent = {0.03F, 0.03F}},
    .heading = 0.7854F,
    .spacing = 0.0002F,
    .loft = 0.0003F,
    .compression = 0.3F,
    .unevenness = 0.4F,
    .seed = 6U
};

PRESET material_embroidery material_embroidery_fill_stitch = {
    .yarn = {.color = {0.03F, 0.09F, 0.35F}, .fiber = material_fiber_polyester, .diameter = 0.00023F, .plies = 2U, .ply_press = 0.35F, .ply_twist = -300.0F, .reach = 0.012F, .drift = 5.3F, .shade = 0.02F, .wander = 0.02F, .twist = 450.0F, .unevenness = 0.02F},
    .figure = {.rows = {0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0xC0000000U, 0xFE000000U, 0xFFC00000U, 0xFFF00000U, 0xFFFC0000U, 0xFFFE0000U, 0xFFFF8000U, 0xFFFFC000U, 0xFFFFE000U, 0xFFFFF000U, 0xFFFFF000U, 0xFFFFF800U, 0xFFFFFC00U, 0xFFFFFC00U, 0xFFFFFE00U, 0xFFFFFE00U, 0xFFFFFF00U, 0xFFFFFF00U, 0xFFFFFF00U, 0xFFFFFF80U, 0xFFFFFF80U, 0xFFFFFF80U, 0xFFFFFF80U, 0xFFFFFF80U, 0xFFFFFFC0U, 0xFFFFFFC0U}, .extent = {0.05F, 0.05F}},
    .spacing = 0.0002F,
    .stitch = 0.0035F,
    .stagger = 0.333F,
    .loft = 0.0002F,
    .compression = 0.3F,
    .unevenness = 0.3F,
    .seed = 2U
};

PRESET material_quilting material_quilting_diamond = {
    .yarn = {.color = {0.02F, 0.018F, 0.016F}, .fiber = material_fiber_polyester, .diameter = 0.00055F, .plies = 3U, .ply_press = 0.35F, .ply_twist = -260.0F, .reach = 0.012F, .drift = 5.3F, .shade = 0.02F, .twist = 400.0F, .unevenness = 0.02F},
    .pitch = {0.036F, 0.036F},
    .heading = {0.96F, -0.96F},
    .loft = 0.0042F,
    .fullness = 2.4F,
    .stitch = 0.0036F,
    .covering = 0.78F,
    .compression = 0.2F,
    .pucker = 0.00012F,
    .gather = 0.0025F,
    .seed = 3U
};

PRESET material_quilting material_quilting_channel = {
    .yarn = {.color = {0.55F, 0.42F, 0.26F}, .fiber = material_fiber_polyester, .diameter = 0.0007F, .plies = 3U, .ply_press = 0.35F, .ply_twist = -260.0F, .reach = 0.012F, .drift = 5.3F, .shade = 0.02F, .twist = 400.0F, .unevenness = 0.02F},
    .pitch = {0.045F, 0.0F},
    .heading = {1.5708F, 0.0F},
    .loft = 0.006F,
    .fullness = 2.8F,
    .stitch = 0.004F,
    .covering = 0.78F,
    .compression = 0.2F,
    .pucker = 0.00015F,
    .gather = 0.003F,
    .seed = 3U
};
