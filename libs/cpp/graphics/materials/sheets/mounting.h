#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

ROWS(material_patches);

typedef struct SUBJECT(joints) material_sheet_contact {
    material_patches_rows air
        MEANING("Places it does not touch what it lies on, of any number of kinds. It stands over those of the first, and later ones are too fine to lift it, as where an adhesive "
                "never wetted the face");
    float pressure PARAMETER(parameter_unit_one,
        -4.0F,
        4.0F,
        "How much harder than usual it was rubbed down, in standard deviations, which closes every kind of them at once. A stroke or a corner far below 0 comes away there") USUAL(-1.0F, 2.0F);
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height the sheet stands over a pocket, reached over the border of those pockets: a pale rim where that is narrow, a dome where it is wide")
        USUAL(0.0F, 0.0005F);
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief below that shows in the sheet where it touches");
    float drawing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the edges it is drawn tight over and of the hollows it bridges, 0 for a sheet laid without a pull") USUAL(0.0F, 0.1F);
    material_marks grains MEANING("Dust and grit caught beneath it, a depth below 0 standing the sheet up in a tent around each");
#ifdef __METAL_VERSION__
    auto kind(const uint index, const uint seed) const -> material_patches;

    auto met(const Surface_state& held, const Surface_location& own, const uint seed, const Dual<2> tented = 0.0F, const bool stuck = true) const -> struct Sheet_rest;
#endif
} material_sheet_contact;

typedef struct ROLE(join, 0.3F) SUBJECT(joints) material_mounting {
    material_guide outline PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of the sheet, below 0 inside. It covers the whole face where it follows no field");
    material_sheet_contact contact MEANING("Where the paste, the glue or the thread holds it down and where it let go");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the sheet covers");
    float returning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light sent back from behind that reaches the sheet, 1 where it is held down and less where it hangs free");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the sheet over what it lies on, 0 for the thickness it was made with") USUAL(0.0F, 0.002F);
    float roll PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of the edge turned under, 0 for a cut one") USUAL(0.0F, 0.006F);
    float raggedness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of a cut edge from its line") USUAL(0.0F, 0.0005F);
    uint32_t seed SEED("Draw of the pockets and the edge");
    JOIN
} material_mounting;

#ifdef __METAL_VERSION__

#include "graphics/materials/composition.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"

struct Sheet_rest {
    Dual<2> parted MEANING("Share of the texel where the sheet does not touch") = 0.0F;
    Dual<2> rise MEANING("Meters it stands over the place it would touch at") = 0.0F;
    float speck MEANING("Share of the texel over a grain") = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTACT]

inline auto material_sheet_contact::kind(const uint index, const uint seed) const -> material_patches {
    const material_patches stated = air.first[index];
    return with<&material_patches::seed>(stated, branch(branch(seed, 2U), index) + stated.seed);
}

inline auto material_sheet_contact::met(const Surface_state& held, const Surface_location& own, const uint seed, const Dual<2> tented, const bool stuck) const -> Sheet_rest {
    constexpr float parting = 2.0e-5F;
    constexpr float surest = 4.0F;
    const bool spans = stuck && drawing * held.surroundings.finest > 0.0F;
    const Dual<2> bridge = spans ? max(-local_relief(held, drawing).without_unresolved_variance(), 0.0F) : Dual<2>();
    const float tight = stuck ? metal::saturate(held.shape(drawing).convexity.x * drawing) : 0.0F;
    const Dual<2> clear = bridge + tented;
    const float lifted = (positive_part(clear).value - positive_part(clear - parting).value) / parting;
    const auto open = [&](const uint index) {
        const auto pockets = [&](const float loosened) { return kind(index, seed)(own, loosened - surest * tight - pressure); };
        return lifted > 0.0F ? mix(pockets(0.0F), pockets(surest), lifted) : pockets(0.0F);
    };
    const Impression tents = grains.active() ? grains.landed(held.site) : Impression{};
    const Dual<2> pocket = air.count > 0U ? open(0U) : Dual<2>();
    const Dual<2> pockets =
        1.0F - fold(Steps<field_rows_limit>(metal::subsat(air.count, 1U)), 1.0F - pocket, [&](const uint index, const Dual<2> closed) { return closed * (1.0F - open(index + 1U)); });
    return {pockets + (1.0F - pockets) * tents.pressed, pocket * lift + bridge + tents.rise, metal::saturate(2.0F * safe_div(tents.rise.value, -grains.depth * grains.size) - 1.0F)};
}

// --- [MOUNTING]

[[gnu::always_inline]] inline auto material_mounting::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const Sheet_rest rest = contact.met(held, held.site, seed);
    const float laid = thickness > 0.0F ? thickness : second.surface.thickness;
    const bool shaped = outline.field != 0U;
    const Dual<2> inside = shaped ? ragged_edge(held.site, raggedness, branch(seed, 1U)) - outline.edge(held.site) : Dual<2>(INFINITY);
    const auto turned = [&]() __attribute__((always_inline)) {
        const Dual<2> lip = saturate(inside / laid);
        return laid * (sqrt(max(lip * (2.0F - lip), 0x1p-12F)) - smoothstep(roll, roll + 2.0F * laid, inside));
    };
    const Dual<2> rim = shaped && roll * laid > 0.0F ? turned() : Dual<2>();
    const graphics::shading::Sheet behind = graphics::shading::sheet_light(held.surface);
    const float backing = held.surface.opacity;
    const graphics::shading::Sheet below{behind.reflected * (returning * backing), metal::mix(float3(1.0F), behind.transmitted, backing)};
    const auto mounted = with<&shading_surface_properties::thin_wall, &shading_surface_properties::thickness, &shading_surface_properties::opacity>(
        graphics::shading::lit_through(second.surface, laid_over(graphics::shading::sheet_light(second.surface), below)),
        metal::mix(second.surface.thin_wall, held.surface.thin_wall, backing),
        held.surface.thickness > 0.0F || backing < 1.0F ? held.surface.thickness * backing + second.surface.thickness : 0.0F,
        1.0F);
    const Dual<2> followed = (1.0F - rest.parted) * contact.following;
    const Dual<2> texture = held.surroundings.finest > 0.0F ? local_relief(held, metal::max(held.surroundings.finest, contact.drawing)) : held.coat - held.coat.value;
    const Dual<2> offset = held.coat - texture * (1.0F - followed) + rest.rise + laid + rim;
    const Surface_sheet suspended = with<&Surface_sheet::height>(second.sheet, second.sheet.height + offset.value);
    const Surface_state raised = second.with<&Surface_state::sheet>(suspended).raised(offset);
    const Dual<2> cover = area * (shaped ? shape_coverage(-inside) : Dual<2>(1.0F)) * second.surface.opacity;
    return covered(held, raised.with<&Surface_state::surface>(mounted), cover, followed.value);
}

#endif
