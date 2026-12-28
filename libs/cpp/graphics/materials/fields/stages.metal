#include "graphics/materials/forming.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/preparation.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/kernel.h"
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

    auto placed(const Field_site there, const field_basis basis) const -> Field_site { return textures.placed(there, basis); }

    [[gnu::always_inline]] auto surface(const uint) const -> Surface_state {
        const Pattern_period period(at.period().xy, stretch);
        Surface_state bare = unformed(at.location());
        bare.period = period;
        bare.unit.period = period.length;
        return bare;
    }

    auto measured(const metal_table_texture, const uint property, const float) const -> Field_sample {
        return Field_sample(property == uint(material_property_sky) ? float4(0.0F, 0.0F, 1.0F, 1.0F) : float4(0.0F));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE("material_fields", kernel, material_fields, void FIELD_KINDS(FIELD_TYPE_AFTER) SURFACE_FIELDS(SURFACE_FIELD_AFTER));
INSTANTIATE("material_fields_plane", kernel, fields_plane, Bare_surface FIELD_KINDS(FIELD_TYPE_AFTER) SURFACE_FIELDS(SURFACE_FIELD_AFTER));
