#include "graphics/materials/baking/region.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/preparation.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/kernel.h"
#include "types.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Plane_host {
    Field_textures textures;
    Field_site at;
    Pattern_period period;

    auto extent() const -> float2 { return textures.extent(); }

    auto picture(const uint slot) const -> Texture_picture { return textures.picture(slot); }

    auto placed(const Field_site there, const field_basis basis) const -> Field_site { return textures.placed(there, basis); }

    [[gnu::always_inline]] auto surface(const uint) const -> Surface_state {
        Surface_state bare = unformed(at.location());
        bare.period = period;
        bare.unit.period = period.length;
        return bare;
    }

    auto measured(const metal_table_texture, const float4 otherwise) const -> Field_sample { return Field_sample(otherwise); }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE("material_fields", kernel, material_fields, void FIELD_KINDS(FIELD_TYPE_AFTER) SURFACE_FIELDS(SURFACE_FIELD_AFTER));

[[kernel]] void material_guide_drawn(metal::texture2d<float, metal::access::write> map [[texture(0)]],
    const device uchar* chain [[buffer(0)]],
    const constant field_grid& grid [[buffer(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Texture_picture* pictures [[buffer(5)]],
    const constant field_lane& lane [[buffer(6)]]) {
    const uint2 cell = grid_position();
    const Field_site at = grid_site(grid, uint3(cell, 0U));
    const Plane_host host{{pictures, float2(grid.extent)}, at, period_of(region)};
    fields_read(chain, surface_fields(), at, host, 0U, [&](const uint count, const auto read, const Field_sample found) __attribute__((always_inline)) {
        read.step().result != 0U ? map.write(prepared_texel(field_texel_moments, lane, found), cell) : void();
        return count + 1U;
    });
}

[[kernel]] void material_guide_reduced(metal::texture2d<float, metal::access::read> finer [[texture(0)]], metal::texture2d<float, metal::access::write> coarser [[texture(1)]]) {
    const uint2 cell = grid_position();
    const uint2 last(finer.get_width() - 1U, finer.get_height() - 1U);
    const auto tap = [&](const uint2 step) { return finer.read(metal::min(2U * cell + step, last)).xy; };
    const metal::float4x2 taps(tap(uint2(0U, 0U)), tap(uint2(1U, 0U)), tap(uint2(0U, 1U)), tap(uint2(1U, 1U)));
    const metal::float2x4 lanes = metal::transpose(taps);
    const float mean = metal::dot(lanes[0], float4(0.25F));
    const float4 apart = lanes[0] - mean;
    coarser.write(float4(mean, metal::dot(lanes[1] + apart * apart, float4(0.25F)), 0.0F, 0.0F), cell);
}
