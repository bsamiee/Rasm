#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../coatings/films.h"
#include "../stage.h"
#include "../structure/layering.h"
#include "../structure/strands.h"
#include "../textiles/weave.h"
#include "../textiles/yarn.h"

#ifdef __METAL_VERSION__
#include "../../shading/strewing.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.3F) material_chips {
    material_strands chips MEANING("Bundles of parallel fibers pressed over one another");
    material_fiber fiber;
    packed_float3 color COLOR("Color of a mass of the fibers, linear Rec.709");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of a bundle's slope against the face, which makes it flash alone") USUAL(0.0F, 0.1F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between bundles") USUAL(0.0F, 0.3F);
    float tow_pitch PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance between the fine fiber packets across a bundle");
    float tow_rise PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Height of fiber packets above the pressed bundle");
    STAGE
} material_chips;

typedef struct ROLE(substance, 0.3F) material_composite {
    material_weave cloth MEANING("Woven reinforcement, a diameter of 0 for none");
    material_chips chopped MEANING("Chopped reinforcement, a density of 0 for none");
    packed_float3 matrix COLOR("Color of the resin that fills the plate, linear Rec.709");
    float matrix_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that resin");
    float ply PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of each reinforcement ply, 0 for a skin");
    uint32_t plies PARAMETER(parameter_unit_one, 1, 64, "Number of reinforcement plies in the laminate");
    float interleaf PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the resin between plies");
    float crossing PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Angle of alternate plies to the face ply");
    float voids PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Volume share of air caught when the resin cures");
    float void_size PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Largest air pocket that remains after curing");
    uint32_t seed MEANING("Draw of the reinforcement layup");
    material_coating finish MEANING("Clear film over the plate");
    STAGE
} material_composite;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHOPPED_FIBERS]

inline auto material_chips::operator()(const Surface_state held) const -> Surface_state {
    const Strand_sample sample = chips(straight_guide(held.stock, 0.0F));
    const float cover = sample.coverage();
    const float resolved = sample.order > 0.0F ? noise_visibility(metal::length(sample.offset().slope) / chips.width) : 0.0F;
    const float3 draw = normal_quantile(unit_draws(pcg(uint3(sample.element, 1U, 0U))));
    const float2 way = sample.direction(held.stock);
    const float3 normal = metal::normalize(float3(tilt * resolved * draw.xy, 1.0F));
    const Cloth_sample laid = Cloth_sample::lying(fiber,
        float3(color) * lognormal(shade * resolved, draw.z),
        safe_normalize(float3(way, -metal::dot(way, normal.xy) / normal.z)),
        normal,
        0.0F,
        0.5F * fiber.roundness * fiber.roundness,
        sample.element);
    const Surface_state plate = (laid * cover).bedded(held);
    const auto towed = [&] {
        const Dual<2> phase = sample.offset() / tow_pitch;
        const float seen = sample.order > 0.0F ? noise_visibility(metal::length(phase.slope)) : 0.0F;
        const float power = 0.5F * M_PI_F * M_PI_F * tow_rise * tow_rise * cover;
        const Dual<2> spread = sample.order > 0.0F ? hidden(phase, power, seen) : held.stock.hidden(power / (tow_pitch * tow_pitch));
        return (0.5F + 0.5F * seen * cospi(phase * 2.0F)) * (tow_rise * cover) + spread;
    };
    const Dual<2> packets = tow_pitch * tow_rise * cover > 0.0F ? towed() : Dual<2>();
    return plate.with<&Surface_state::surface, &Surface_state::constituent>(roughened(plate.surface, sample.spread, held.stock), cover > 0.5F ? 1U : held.constituent)
        .raised(sample.height + packets + held.stock.hidden(2.0F * tilt * tilt * cover, resolved));
}

// --- [LAMINATE]

inline auto material_composite::operator()(const Surface_state held) const -> Surface_state {
    const auto matrix_surface = dielectric_surface(float3(matrix), matrix_roughness);
    const auto resin = [&](const Surface_state raw, const uint index) {
        return raw.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::element>(matrix_surface, 0U, branch(raw.element ^ seed, index));
    };
    const auto reinforced = [&](const Surface_state raw, const uint index) {
        const Surface_state filled = resin(raw, index);
        const Surface_location at = raw.stock;
        const auto axis = rotation(-crossing * float(index & 1U));
        const auto oriented = [&](const float3 value) { return float3(axis * value.xy, value.z); };
        const float2 repeat(cloth.warp.pitch + chopped.chips.length, cloth.weft.pitch + chopped.chips.width);
        const float2 shift = index > 0U ? repeat * unit_draws(uint2(filled.element)).xy : float2(0.0F);
        const Surface_location stock{oriented(at.point) + float3(shift, float(index) * ply), oriented(at.dx), oriented(at.dy)};
        const Surface_state arranged = filled.with<&Surface_state::stock>(stock);
        const auto woven = [&] {
            const Surface_state fibers = cloth(arranged);
            return laid_in(arranged, fibers).with<&Surface_state::constituent>(uint(fibers.surface.opacity > 0.5F));
        };
        const Surface_state layer = cloth.warp.yarn.diameter > 0.0F ? woven() : arranged;
        return (chopped.chips.density > 0.0F ? chopped(layer) : layer).with<&Surface_state::stock>(at);
    };
    const auto porous = [&](const Surface_state bonded) {
        const Surface_location at = bonded.stock;
        struct Pores {
            Dual<2> share;
            Dual<2> depth;
        };

        const auto open = [](const Pores before, const Strewn<3> pocket) {
            const Dual<2> bowl = (1.0F - length_squared(pocket.local)) * pocket.radius;
            return Pores{max(before.share, coverage(-bowl)), max(before.depth, bowl)};
        };
        const auto merged = [&](const Pores before, const Pores found, const Strewn_level level) {
            const Dual<2> opening = found.share * level.seen + level.covered();
            const Dual<2> cavity = found.depth * level.seen + level.covered() * (0.4F * level.radius) + at.hidden(1.6F * level.share, level.seen);
            return Pores{before.share + (1.0F - before.share) * opening, before.depth + (1.0F - before.share) * cavity};
        };
        const float loading = -metal::log(1.0F - voids);
        const Pores pores = strewn<3>({.share = loading, .size = void_size, .least = 0.3F, .levels = 2U}, at, branch(seed, 1U), Pores{}, open, merged);
        const float open_area = pores.share.value;
        return bonded.replaced(matrix_surface, pores.share, 2U)
            .with<&Surface_state::pores, &Surface_state::local_visibility>(metal::max(bonded.pores, open_area), bonded.local_visibility * (1.0F - 0.5F * open_area))
            .raised(-pores.depth);
    };
    const auto cured = [&](const Surface_state plate) { return voids * void_size > 0.0F ? porous(plate) : plate; };
    const Surface_location at = held.stock;
    const auto cut = [&] {
        const Dual<2> depth(-at.point.z, float2(-at.dx.z, -at.dy.z));
        const auto laid = [&](const uint index) { return reinforced(held, index); };
        const auto binder = [&](const uint index) { return resin(held, index); };
        return cured(Ply_section::at(depth, ply, ply, plies).joined(interleaf, laid, binder));
    };
    const auto face = [&](const Surface_state raw) { return cured(reinforced(raw, 0U)); };
    const bool sawn = ply > 0.0F && (at.point.z < -0.5F * ply || metal::abs(at.normal().z) < 0.5F);
    return sawn ? cut() : finish.over(held, face);
}

#endif
