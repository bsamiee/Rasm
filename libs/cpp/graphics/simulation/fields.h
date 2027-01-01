#pragma once

#include "data/parameters/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/numerics/grid.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"

#include "domain.h"
#else
#include <stddef.h>
#include <stdint.h>

#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/lowering.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct simulation_row {
    uint32_t stride MEANING("Bytes from this row to the next");
    uint32_t type MEANING("Kind of its record, in a list that holds several");
    uint32_t chain MEANING("Bytes from this row to the fields its record follows, their pictures behind them. 0 where it follows none");
    uint32_t reserved;
} simulation_row;

static_assert(sizeof(simulation_row) == 16U && alignof(simulation_row) == 4U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct simulation_fields {
    const field_node* _Nullable COUNTED_BY(field_count) fields
        MEANING("Pictures, volumes, noises, strokes, clocks and results of other solvers, which shapes and controls name by their place, counted from 1. Each reads those before it alone. A picture "
                "names its texture. One finer than the cells brings its smaller levels, or it is read at single points");
    size_t field_count;
    const field_control* _Nullable COUNTED_BY(control_count) controls
        MEANING("Numbers of the scene that follow a field. rows is 0 for a number of the scene itself, else the place in the scene of the list it lies in, counted from 1, and row its entry");
    size_t control_count;
} simulation_fields;

#pragma clang assume_nonnull end

#else

template <typename Record>
struct Followed_row {
    Record record;
    float4 followed;
};

struct Shape_fields {
    Field_textures textures;
    simulation_shape shape;

    auto extent() const -> float2 { return textures.extent(); }

    auto picture(const uint slot) const { return textures.picture(slot); }

    auto surface(const uint) const -> Field_sample { return Field_sample(); }

    [[gnu::always_inline]] auto placed(const Field_site at, const field_basis basis) const -> Field_site {
        const auto turned = [&](const float3 way) { return graphics::shading::inverse_rotated(float4(shape.turn), way); };
        const Field_site piece = with<&Field_site::point, &Field_site::dx, &Field_site::dy, &Field_site::sides>(
            at, turned(at.point - float3(shape.center)), turned(at.dx), turned(at.dy), metal::array<metal::packed_float3, 2>{});
        const float3 half_size = metal::max(float3(shape.extent), FLT_MIN);
        const auto shown = [&](const float3 origin, const float3 whole) __attribute__((always_inline)) {
            const float3 share = float3(0.5F, -0.5F, 0.5F) / whole;
            return with<&Field_site::point, &Field_site::dx, &Field_site::dy>(piece, origin + piece.point * share, piece.dx * share, piece.dy * share);
        };
        switch (basis) {
        case field_basis_site:
        case field_basis_stock:
            return at;
        case field_basis_piece:
            return piece;
        case field_basis_frame:
            return shown(float3(0.5F), half_size);
        case field_basis_side:
            return shown(float3(0.0F), float3(metal::min(half_size.x, half_size.y)));
        }
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto cell_site(const Grid grid, const float3 point, const float time, const float interval) -> Field_site {
    const float3 reach = metal::select(float3(0.0F), grid.spacing, grid.cells > 1);
    return Field_site(Surface_location{point, float3(reach.x, 0.0F, 0.0F), float3(0.0F, reach.yz)}, time, interval);
}

template <typename Record>
static inline auto row_record(const device uchar* const row) -> Record {
    return *reinterpret_cast<const device Record*>(row + sizeof(simulation_row));
}

template <typename Record, typename Host, typename... Type>
[[gnu::always_inline]] static inline auto row_followed(
    const device uchar* const row, const Record stated, const Field_types<void, Type...> types, const Field_site at, const simulation_shape shape, const Host host) -> Followed_row<Record> {
    const uint chain = reinterpret_cast<const device simulation_row*>(row)->chain;
    const auto driven = [&]() __attribute__((always_inline)) {
        const device uchar* const fields = row + chain;
        const float2 reach = float3(shape.extent).xy;
        Followed_row<Record> taken{stated, float4(1.0F)};
        thread uchar* const bytes = reinterpret_cast<thread uchar*>(&taken.record);
        fields_read(fields,
            types,
            at,
            host(Field_textures::behind(fields, 2.0F * reach, float3(shape.center).xy - reach)),
            0U,
            [&](const uint count, const auto read, const Field_sample found) __attribute__((always_inline)) {
                const device field_follower* const following = read.followers() + read.step().own;
                each(Steps<field_controls_limit>(uint(read.step().followers)), [&](const uint index) {
                    const field_control control = following[index].control();
                    control.store(control(found), bytes);
                });
                taken.followed = read.step().result != 0U ? found.value : taken.followed;
                return count + 1U;
            });
        return taken;
    };
    return fields_kinds != 0U && chain != 0U ? driven() : Followed_row<Record>{stated, float4(1.0F)};
}

template <typename Record>
[[gnu::always_inline]] static inline auto row_followed(const device uchar* const row, const Record stated, const simulation_shape shape, const Field_site at) -> Followed_row<Record> {
    return row_followed(row, stated, shared_fields(), at, shape, [&](const Field_textures textures) { return Shape_fields{textures, shape}; });
}

#endif
