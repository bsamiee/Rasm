#include <metal_stdlib>

#include "graphics/materials/program.h"
#include "subject.hpp"

namespace limits {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Stage>
static auto formed(const Stage& stage, const Surface_state before) -> Surface_state {
    return stage(before, before, Dual<2>(0.5F));
}

template <typename Stage>
    requires requires(const Stage& stage, const Surface_state before) { stage(before); }
static auto formed(const Stage& stage, const Surface_state before) -> Surface_state {
    return stage(before);
}

template <typename Event>
    requires requires(const Event& event, const Surface_state before) { event.lost(before); }
static auto formed(const Event& event, const Surface_state before) -> Surface_state {
    return worn_by(before, event);
}

template <typename Stage>
static auto form(const std::span<const std::byte> record, const Site& site, const std::span<float> texel) -> void {
    const Stage& stage = *reinterpret_cast<const Stage*>(record.data());
    const Surface_state before = unformed(Surface_location{float3(site.at[0], site.at[1], site.at[2]), float3(site.texel, 0.0F, 0.0F), float3(0.0F, site.texel, 0.0F)});
    const material_texel seen = texel_of(formed(stage, before), 1.0F);
    __builtin_memcpy(texel.data(), &seen, sizeof(seen));
}

auto texel_lanes() -> std::size_t { return sizeof(material_texel) / sizeof(float); }

}

// --- [TABLES] --------------------------------------------------------------------------

#undef MATERIAL_STAGE
#undef MATERIAL_JOIN
#undef MATERIAL_WEAR
#undef MATERIAL_BREAK
#define MATERIAL_STAGE(stage) static_assert(sizeof(stage) > 0U)
#define MATERIAL_JOIN(stage) static_assert(sizeof(stage) > 0U)
#define MATERIAL_WEAR(stage) static_assert(sizeof(stage) > 0U)
#define MATERIAL_BREAK(stage) static_assert(sizeof(stage) > 0U)

#include ROWS

namespace limits {

auto subjects() -> std::span<const Subject> { return listed_subjects; }

auto properties() -> std::span<const Property> { return listed_properties; }

}
