#include "graphics/materials/baking/region.h"
#include "graphics/materials/cement/formwork.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/texel.h"
#include "graphics/materials/tooling/lanes.h"
#include "graphics/materials/weathering/growth.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/preparation.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/kernel.h"
#include "place.h"
#include "reading.h"
#include "surface_readings.h"

// --- [VALUES] --------------------------------------------------------------------------

#define SURFACE_FIELD_AFTER(type) , type

// --- [TYPES] ---------------------------------------------------------------------------

struct Bare_surface {
    Field_textures textures;
    Field_site at;
    float stretch;

    auto extent() const -> float2 { return textures.extent(); }

    auto picture(const uint slot) const -> Texture_picture { return textures.picture(slot); }

    [[gnu::always_inline]] auto placed(const Field_site there, const field_basis basis) const -> Field_site { return textures.placed(there, basis); }

    [[gnu::always_inline]] auto surface(const uint) const -> Surface_state { return unformed(at.location()).with<&Surface_state::period>(Pattern_period(at.period().xy, stretch)); }

    auto measured(const shading_texture_table, const shading_texture_table, const uint property, const float) const -> Field_sample { return Field_sample(flat_relief(property)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[visible, gnu::noinline]] auto material_guide_sample(const device void* const source, const Surface_location& at) -> Field_sample {
    const device field_grid* const grid = static_cast<const device field_grid*>(source);
    const device void* const chain = grid + 1;
    const Field_site site(at);
    const Bare_surface host{grid_textures(chain, *grid), site, grid->stretch};
    return fields_sampled<1U>(chain, Field_types<void FIELD_KINDS(FIELD_TYPE_AFTER) SURFACE_FIELDS(SURFACE_FIELD_AFTER)>{}, site, host)[0];
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE("material_fields", kernel, material_fields, void FIELD_KINDS(FIELD_TYPE_AFTER) SURFACE_FIELDS(SURFACE_FIELD_AFTER));
INSTANTIATE("material_fields_plane", kernel, fields_plane, Bare_surface FIELD_KINDS(FIELD_TYPE_AFTER) SURFACE_FIELDS(SURFACE_FIELD_AFTER));
