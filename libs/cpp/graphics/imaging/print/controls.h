#pragma once

#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/numerics/iteration.h"
#include "processes.h"

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Object_map {
    field_picture ids;

    template <typename Read>
    [[gnu::always_inline]] auto operator()(const Field_site at, const Read read) const -> Field_sample {
        const auto sampling = ids.sampling == field_sampling_fixed ? field_sampling_fixed : field_sampling_nearest;
        return with<&field_picture::sampling>(ids, sampling)(at, read);
    }
};

struct Plate_setting {
    uint choice;
    float dryness;
};

struct Plate_fields {
    const device imaging_print_process& process;
    const device uchar* chain;

    [[gnu::noinline]] auto at(const uint index, const float2 point, const float pitch) const -> Plate_setting {
        const device imaging_print_plate& plate = print_plates(process)[index];
        const Plate_setting plain{plate.choice, plate.press.dryness};
        const auto driven = [&]() __attribute__((always_inline)) {
            const uint start = index * uint(sizeof(imaging_print_plate));
            const Field_site site(Surface_location{float3(point, 0.0F), float3(pitch, 0.0F, 0.0F), float3(0.0F, pitch, 0.0F)}, process.time);
            const auto pictures = Field_textures::behind(chain, float2(process.size), float2(process.place) - 0.5F * float2(process.size));
            return fields_read(chain, shared_fields(fields_form), site, pictures, plain, [&](const Plate_setting held, const auto read, const Field_sample found) __attribute__((always_inline)) {
                const device field_follower* const following = read.followers() + read.step().own;
                return fold(Steps<field_controls_limit>(uint(read.step().followers)), held, [&](const uint item, const Plate_setting previous) __attribute__((always_inline)) {
                    const device field_follower& row = following[item];
                    const auto chosen = [&] {
                        const auto sample = read.step().type == field_kind_picture ? read.template sampled<Object_map>(read.step().reach == field_reach_texel ? site : pictures.whole(site)) : found;
                        const float number = sample.routed(row.lane).value.x;
                        const device field_knot* const knots = reinterpret_cast<const device field_knot*>(reinterpret_cast<const device uchar*>(&row) + row.first);
                        const uint past = partition_point(0U, row.knots, [&](const uint knot) { return knots[knot].at <= number; });
                        const float choice = row.knots > 0U ? knots[metal::subsat(past, 1U)].value.x : number;
                        const float rounded = metal::rint(choice);
                        return rounded > 0.0F && rounded <= float(process.alternatives) ? uint(rounded) : 0U;
                    };
                    const uint offset = row.offset - start;
                    return offset == __builtin_offsetof(imaging_print_plate, choice)          ? Plate_setting{chosen(), previous.dryness}
                           : offset == __builtin_offsetof(imaging_print_plate, press.dryness) ? Plate_setting{previous.choice, metal::saturate(row.answer(found).x)}
                                                                                              : previous;
                });
            });
        };
        return fields_form == field_chain_form_none ? plain : driven();
    }
};

#endif
