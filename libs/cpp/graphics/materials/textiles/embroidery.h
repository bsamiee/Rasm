#pragma once

#include "weave.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) material_embroidery {
    material_yarn yarn;
    material_weave_figure figure MEANING("Area the stitches cover");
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

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_embroidery::operator()(const Surface_state held) const -> Surface_state {
    constexpr float middle = 0.5F;
    const auto turn = rotation(heading);
    const float cell = 0.5F * metal::min(figure.extent.x, figure.extent.y) / float(material_weave_figure_side);
    const auto drawn = [&](const float2 local) { return figure_share(figure, turn * local); };
    const auto padded = [&](const float2 local) {
        const float inside = metal::saturate((drawn(local) - middle) / middle);
        return loft * metal::sqrt(inside * (2.0F - inside));
    };
    const auto near = [&](const float2 point, const float pixel) {
        const float2 local = point * turn;
        const float first = metal::floor(local.y / spacing - 0.5F);
        const auto sewn = [&](const uint index) {
            const float row = first + float(index);
            const uint key = pcg(uint3(as_type<uint>(int(row)), seed, 1U)).x;
            const float strayed = unevenness * spacing * undulation(key, local.x / cell).value.x;
            const float2 center(local.x + strayed, (row + 0.5F) * spacing);
            const float nudge = 0.25F * cell;
            const float level = padded(center);
            const float climb = (padded(center + float2(nudge, 0.0F)) - padded(center - float2(nudge, 0.0F))) / (2.0F * nudge);
            const float place = stitch > 0.0F ? metal::fract(local.x / stitch + stagger * row) - 0.5F : 0.0F;
            const float dip = 4.0F * place * place;
            const float sunk = dip * dip * yarn.diameter;
            Yarn_section section = yarn_section(yarn, {local.x, float2(0.0F, local.y - center.y), turn[0], level - sunk, climb - (stitch > 0.0F ? 16.0F * place * dip * yarn.diameter / stitch : 0.0F), 1.0F - compression, 0.5F * yarn.diameter, 1.0F, key}, pixel);
            section.cover *= metal::smoothstep(middle - pixel / cell, middle + pixel / cell, drawn(center));
            return section;
        };
        const metal::array<Yarn_section, 2> sections{{sewn(0U), sewn(1U)}};
        return yarn_layered(sections, [&](const uint index) { return yarn_shaded(yarn, sections[index], yarn.color.rgb, pixel); });
    };
    const auto far = [&](const float width) {
        const float2 point = held.stock.point.xy;
        const float reach = metal::max(width / cell, 1.0F);
        Cloth_sample mean = yarn_averaged(yarn, yarn.color.rgb, turn[0], 0.0F, compression);
        mean.normal.w = padded(point * turn);
        return mean * metal::smoothstep(-0.5F, 0.5F, (figure_share(figure, point) - middle) / reach);
    };
    const auto laid = [&] {
        const Cloth_sample sample = cloth_sampled<3U>(held.stock, spacing, near, far);
        const Surface_state sewn = sample.over(held, 0.0F);
        const float cover = metal::saturate(sample.color.a);
        auto surface = phase_mixed(held.surface, sewn.surface, cover);
        surface.opacity = metal::max(held.surface.opacity, cover);
        return held.raised((sewn.height - held.height) * cover).with<&Surface_state::surface, &Surface_state::element>(surface, cover > middle ? sewn.element : held.element);
    };
    return metal::all(figure.extent > 0.0F) ? laid() : held;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_embroidery material_embroidery_satin_stitch = {
    .yarn = {.color = {0.62F, 0.05F, 0.04F, 1.0F}, .fiber = material_fiber_polyester, .diameter = 0.00023F, .plies = 2U, .ply_twist = -300.0F, .reach = 0.012F, .shade = 0.02F, .wander = 0.02F, .twist = 450.0F, .unevenness = 0.02F},
    .figure = {.rows = {0xE0000FF0U, 0x70000FF0U, 0x3C0007F8U, 0xE0001FCU, 0x78001FFU, 0x1C003FFU, 0xE003FFU, 0x7003FFU, 0x3801FFU, 0x1C00E7U, 0xE0007U, 0xF0003U, 0x70000U, 0x78000U, 0x40038000U, 0xE003C000U, 0xF003C000U, 0xF001C000U, 0xF8E1E000U, 0xFBF0E000U, 0xFFE8F000U, 0xFFDC7000U, 0xFFBC3800U, 0xFF7C1C00U, 0xFEF80E00U, 0x1DF80700U, 0x3F00380U, 0xE3FC01E0U, 0xE3FF0070U, 0xD9FF803CU, 0xB9FFC00EU, 0x79FF8007U}, .extent = {0.05F, 0.05F}},
    .heading = 0.7854F,
    .spacing = 0.0004F,
    .loft = 0.0006F,
    .compression = 0.45F,
    .unevenness = 0.3F,
    .seed = 2U
};

PRESET material_embroidery material_embroidery_fill_stitch = {
    .yarn = {.color = {0.03F, 0.09F, 0.35F, 1.0F}, .fiber = material_fiber_polyester, .diameter = 0.00023F, .plies = 2U, .ply_twist = -300.0F, .reach = 0.012F, .shade = 0.02F, .wander = 0.02F, .twist = 450.0F, .unevenness = 0.02F},
    .figure = {.rows = {0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0x0U, 0xC0000000U, 0xFE000000U, 0xFFC00000U, 0xFFF00000U, 0xFFFC0000U, 0xFFFE0000U, 0xFFFF8000U, 0xFFFFC000U, 0xFFFFE000U, 0xFFFFF000U, 0xFFFFF000U, 0xFFFFF800U, 0xFFFFFC00U, 0xFFFFFC00U, 0xFFFFFE00U, 0xFFFFFE00U, 0xFFFFFF00U, 0xFFFFFF00U, 0xFFFFFF00U, 0xFFFFFF80U, 0xFFFFFF80U, 0xFFFFFF80U, 0xFFFFFF80U, 0xFFFFFF80U, 0xFFFFFFC0U, 0xFFFFFFC0U}, .extent = {0.05F, 0.05F}},
    .spacing = 0.0002F,
    .stitch = 0.0035F,
    .stagger = 0.333F,
    .loft = 0.0002F,
    .compression = 0.3F,
    .unevenness = 0.3F,
    .seed = 2U
};
