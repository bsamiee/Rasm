#pragma once

#include "bonds.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "unit_list.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_layout {
    material_bond bond MEANING("Pattern the units are laid in, and the joints between them");
    packed_float3 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Finished length, height and depth of a whole unit, as the yard sells it");
    float margin PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Room left where the layout meets the edges of its wall, apart from its joints") USUAL(0.0F, 0.01F);
    material_lot_rows lots MEANING("Lots the units come from, for every kind that names none of its own");
    material_unit_object_rows objects SUPPLIED("What belongs to each object the layout lies on");
    uint32_t seed SEED("Draw of the units");
#ifdef __METAL_VERSION__
    auto wall(const uint object, const Pattern_period period) const -> struct Set_out_wall;
    auto drawn(const struct Unit_place unit, const material_unit_choice_rows choices, const uint object) const -> struct Unit_draw;
#endif
} material_layout;

#ifdef __METAL_VERSION__

struct Set_out_wall {
    material_unit_object object MEANING("What belongs to the wall, a default one where nothing was supplied");
    Bond_module module;
    Unit_box edges MEANING("What the layout fills, from the first unit it counts");
    Unit_box rows MEANING("Where its rows begin and end, infinite along an axis whose edges saw them");
    float3 line MEANING("Point of the wall that lies at 0 there");

    auto at(const material_layout layout, const float3 place) const -> Unit_place;
};

struct Unit_draw {
    uint element MEANING("Identity the unit draws everything from");
    uint lot MEANING("Name of the lot it came from, 0 for none");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_layout::wall(const uint object, const Pattern_period period) const -> Set_out_wall {
    const uint row = objects.count > 1U ? row_named<&material_unit_object::object>(objects, object) : 0U;
    const material_unit_object held = row < objects.count ? objects.first[row] : material_unit_object{};
    const uint3 landings(uint(held.along), uint(held.up), uint(material_landing_ends));
    const bool3 ended = float3(held.high) > float3(held.low);
    const bool3 sawn = landings != uint(material_landing_ends);
    const float3 room(margin, margin, 0.0F);
    const float3 low = metal::select(float3(-INFINITY, -INFINITY, 0.0F), float3(held.low) - float3(held.origin) + room, ended);
    const float3 high = metal::select(float3(INFINITY), float3(held.high) - float3(held.origin) - room, ended);
    const Bond_module module = bond.module(float3(size), period);
    const Unit_box rows{metal::select(low, float3(-INFINITY), sawn), metal::select(high, float3(INFINITY), sawn)};
    const auto landed = [&] {
        const Unit_place first = bond.at(float3(0.0F, 0.0F, low.z), rows, module);
        const float3 joint = float3(first.whole.low) - 0.5F * float3(bond.jointed(first.low_joints[0]).width, bond.jointed(first.low_joints[1]).width, 0.0F);
        const float3 middle = 0.5F * (float3(first.whole.low) + float3(first.whole.high));
        return metal::select(metal::select(float3(0.0F), joint, landings == uint(material_landing_joint)), middle, landings == uint(material_landing_middle));
    };
    const float3 shift = metal::any(sawn) ? landed() : float3(0.0F);
    return {held, module, {low + shift, high + shift}, rows, float3(held.origin) - shift};
}

inline auto Set_out_wall::at(const material_layout layout, const float3 place) const -> Unit_place {
    const Unit_place found = layout.bond.at(metal::clamp(place - line, float3(edges.low), float3(edges.high)), rows, module);
    const auto moved = [&](const Unit_box box) { return Unit_box{float3(box.low) + line, float3(box.high) + line}; };
    const Unit_box piece{metal::max(float3(found.piece.low), float3(edges.low)), metal::min(float3(found.piece.high), float3(edges.high))};
    return with<&Unit_place::whole, &Unit_place::piece>(found, moved(found.whole), moved(piece));
}

inline auto material_layout::drawn(const Unit_place unit, const material_unit_choice_rows choices, const uint object) const -> Unit_draw {
    const auto stated = [](const device int32_t* const place) { return int3(place[0], place[1], place[2]); };
    const auto other = [&](const uint index) { return metal::any(stated(choices.first[index].address) != int3(unit.address)); };
    const uint row = fold(Steps<field_rows_limit>(choices.count), 0U, [](const uint, const uint held) { return held + 1U; }, other);
    const material_unit_choice choice = row < choices.count ? choices.first[row] : material_unit_choice{};
    const int3 place = row < choices.count ? int3(choice.drawn[0], choice.drawn[1], choice.drawn[2]) : int3(unit.address);
    const uint element = metal::max(hashed(int4(place, as_type<int>(row < choices.count ? choice.object : object)), seed).x, 1U);
    const material_lot_rows own = unit.kind - 1U < bond.kinds.count ? bond.kinds.first[unit.kind - 1U].lots : material_lot_rows{};
    const material_lot_rows from = own.count > 0U ? own : lots;
    const uint found = row_drawn<&material_lot::share, &material_lot::name>(from, [&](const uint name) { return unit_draws(element, name).x; });
    return {element, choice.lot != 0U ? choice.lot : found < from.count ? from.first[found].name : 0U};
}

#endif
