#include <metal_stdlib>

#include "evaluation.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "preparation.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto number_order(const float number) -> uint {
    const uint bits = as_type<uint>(number);
    return (bits >> 31U) != 0U ? ~bits : bits | (1U << 31U);
}

static inline auto ordered_number(const uint order) -> float { return as_type<float>((order >> 31U) != 0U ? order & ~(1U << 31U) : ~order); }

struct Measured_texels {
    metal::texture2d<float, metal::access::read> values;

    auto operator()() const -> float { return values.read(grid_position()).x; }
};

struct Measured_rows {
    const device packed_float4* values;

    auto operator()() const -> float { return values[grid_position().x].x; }
};

template <typename Read>
static inline auto distribution_reached(const Read read, device field_distribution& distribution) -> void {
    const float value = read();
    const uint order = number_order(value);
    const auto reached = [&] {
        metal::atomic_fetch_max_explicit(reinterpret_cast<device metal::atomic_uint*>(&distribution.below), ~order, metal::memory_order_relaxed);
        metal::atomic_fetch_max_explicit(reinterpret_cast<device metal::atomic_uint*>(&distribution.above), order, metal::memory_order_relaxed);
        metal::atomic_fetch_add_explicit(reinterpret_cast<device metal::atomic_uint*>(&distribution.count), 1U, metal::memory_order_relaxed);
    };
    metal::isfinite(value) ? reached() : void();
}

template <typename Read>
static inline auto distribution_counted(const Read read, device field_distribution& distribution) -> void {
    const float value = read();
    const float least = ordered_number(~distribution.below);
    const float most = ordered_number(distribution.above);
    const float share = safe_div(value - least, most - least);
    const auto counted = [&] {
        const uint bin = metal::min(uint(share * float(field_distribution_bins)), uint(field_distribution_bins) - 1U);
        metal::atomic_fetch_add_explicit(reinterpret_cast<device metal::atomic_uint*>(&distribution.bins[bin]), 1U, metal::memory_order_relaxed);
    };
    metal::isfinite(value) ? counted() : void();
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_KERNEL("shading_fields_plane", fields_plane, void FIELD_KINDS(FIELD_TYPE_AFTER));
INSTANTIATE_KERNEL("shading_fields_box", fields_box, void FIELD_KINDS(FIELD_TYPE_AFTER));
INSTANTIATE_KERNEL("shading_fields_points", fields_points, void FIELD_KINDS(FIELD_TYPE_AFTER));

[[kernel]] void shading_area_reached(const metal::texture2d<float, metal::access::read> values [[texture(0)]], device field_distribution& distribution [[buffer(0)]]) {
    distribution_reached(Measured_texels{values}, distribution);
}

[[kernel]] void shading_area_counted(const metal::texture2d<float, metal::access::read> values [[texture(0)]], device field_distribution& distribution [[buffer(0)]]) {
    distribution_counted(Measured_texels{values}, distribution);
}

[[kernel]] void shading_pieces_reached(const device packed_float4* values [[buffer(1)]], device field_distribution& distribution [[buffer(0)]]) {
    distribution_reached(Measured_rows{values}, distribution);
}

[[kernel]] void shading_pieces_counted(const device packed_float4* values [[buffer(1)]], device field_distribution& distribution [[buffer(0)]]) {
    distribution_counted(Measured_rows{values}, distribution);
}
