#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/textures.h"
#include "impressions.h"
#include "inks.h"
#include "paper.h"
#include "press.h"
#include "processes.h"
#include "screens.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Printed_surface {
    float3 color;
    float height;
    float2 slope;
    float roughness;
    float opacity;
    float3 ink_transmission;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sample_printed_surface(const uint2 position,
    const uint2 extent,
    const metal::texture2d_array<float, metal::access::sample> impressions,
    const metal::texture2d<float, metal::access::read> inks,
    const metal::texture2d<float, metal::access::sample> tooth_relief,
    const metal::texture2d<float, metal::access::sample> ink_relief,
    const metal::texture2d<float, metal::access::read> lamp,
    const device Print_process& process,
    const constant Paper_sheet& sheet) -> Printed_surface {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const Paper_stock stock = process.stock;
    const float texel = process.texel_size;
    const float2 center(process.center);
    const uint groups = print_groups(process);
    const float2 point = Sheet_window{center, float2(extent) * texel}.place(position, texel);
    const uint field = pcg(uint3(sheet.seed, 2U, 0U)).x;
    const Sheet_form form = sheet_form(sheet, stock.relaxation, stock.tooth_size, point, texel);
    const float kept = 1.0F - form.bare;

    const Sheet_window printed{center, float2(texture_extent(impressions)) * texel};
    const auto films_at = [&](const float2 place, const uint group) { return plate_films(impressions, smooth, printed(place), group, groups); };
    const auto look = [&](const uint group) {
        const Plate_films own = films_at(form.picture, group);
        const auto scattered = [&] {
            constexpr uint taps = 12U;
            const Plate_films sum = fold(Steps<taps>(), own, [&](const uint tap, const Plate_films held) {
                const Sample_point drawn = fibonacci_point(tap, taps);
                return held + films_at(form.picture + drawn.around(-stock.scattering * metal::log(1.0F - drawn.scalar())), group);
            });
            return sum * (1.0F / float(taps + 1U));
        };
        return Print_place{own * kept, (stock.scattering > 0.5F * texel ? scattered() : own) * kept};
    };

    const auto raised_at = [&](const float2 step) {
        const float2 place = form.picture + step * texel;
        const auto carried = [&](const metal::texture2d<float, metal::access::sample> relief) {
            return metal::is_null_texture(relief) ? 0.0F : relief.sample(smooth, Sheet_window{center, float2(texture_extent(relief)) * texel}(place)).r;
        };
        return carried(tooth_relief) + kept * carried(ink_relief);
    };
    const float2 relief_slope = float2(raised_at(float2(1.0F, 0.0F)) - raised_at(float2(-1.0F, 0.0F)), raised_at(float2(0.0F, 1.0F)) - raised_at(float2(0.0F, -1.0F))) / (2.0F * texel);
    const Dual<2> tooth = metal::is_null_texture(tooth_relief) ? Dual<2>(stock.tooth) * tooth_of(stock, form.picture, texel, seeded(process.paper)) : Dual<2>(0.0F);
    const float2 slope = form.slope + relief_slope + tooth.slope;

    const Film_variation clouds{stock.formation, stock.formation_size, stock.formation_size, 0.0F};
    const float formation_gain = 1.0F + stock.formation * varied(clouds, point, texel, branch(field, 1U));
    const Boolean_model flecks{.size = stock.fleck_length, .least = 0.4F, .spacing = stock.fleck_spacing};
    const float fleck_coverage = stock.fleck_spacing > 0.0F ? hairs(flecks, point, texel, branch(field, 2U), 0.25F * stock.tooth_size) : 0.0F;
    const float3 aged_reflectance = metal::pow(float3(sheet.age.color), form.browning);
    const auto show_through = [&] {
        const float behind = fold(Steps<(plate_limit_count + 3U) / 4U>(groups), 0.0F, [&](const uint group, const float held) {
            return held + metal::dot(films_at(float2(-form.picture.x, form.picture.y), group).share, float4(1.0F));
        });
        return 1.0F - stock.show_through * metal::saturate(behind);
    };
    const float backing_transmission = stock.show_through > 0.0F ? show_through() : 1.0F;
    const Band_spectrum paper = sheet_bands(stock) * Band_spectrum::reflecting(aged_reflectance * (formation_gain * backing_transmission * (1.0F - stock.fleck_depth * fleck_coverage)));

    const Print_face face = print_face(process, inks, look);
    const Lamp_response seen{lamp, inks, metal::min(process.count, uint(plate_limit_count))};
    const float3 color = seen(printed_reflectance(paper, face.light), [&](const uint plate) { return films_at(form.picture, plate / 4U)[plate % 4U] * kept; });
    const auto transmitted = [](const float4 returned) { return metal::sqrt(metal::saturate(returned)); };
    return {
        color * (1.0F - form.charred),
        form.height + raised_at(float2(0.0F)) + tooth.value,
        slope,
        metal::max(face.roughness, 0.02F),
        shape_coverage(-form.inside, texel),
        face.light.passed.mapped(transmitted).color()
    };
}

static inline auto shade_printed_surface(const Printed_surface surface, const Sheet_light lamp) -> float4 {
    return premultiply(float4(lamp(surface.color, surface.slope, surface.roughness), surface.opacity));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [RELIEF]

[[kernel]] void sheet_relief(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> loss [[texture(1)]],
    const device Print_process& process [[buffer(0)]],
    constant Paper_sheet& sheet [[buffer(2)]]) {
    const uint2 position = grid_position();
    const float texel = process.texel_size;
    const Sheet_form form =
        sheet_form(sheet, process.stock.relaxation, process.stock.tooth_size, Sheet_window{float2(process.center), float2(texture_extent(output)) * texel}.place(position, texel), texel);
    output.write(float4(form.height, form.slope, shape_coverage(-form.inside, texel)), position);
    write_bound(loss, float4(form.picture, form.bare, form.browning), position);
}

// --- [PRINTED_SURFACE]

[[kernel]] void printed_sheet(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> impressions [[texture(1)]],
    metal::texture2d<float, metal::access::read> inks [[texture(2)]],
    metal::texture2d<float, metal::access::sample> tooth_relief [[texture(3)]],
    metal::texture2d<float, metal::access::sample> ink_relief [[texture(4)]],
    metal::texture2d<float, metal::access::read> lamp [[texture(5)]],
    const device Print_process& process [[buffer(0)]],
    constant Paper_sheet& sheet [[buffer(2)]]) {
    const uint2 position = grid_position();
    const Printed_surface surface = sample_printed_surface(position, texture_extent(output), impressions, inks, tooth_relief, ink_relief, lamp, process, sheet);
    output.write(shade_printed_surface(surface, sheet.light), position);
}

[[kernel]] void printed_sheet_material(metal::texture2d<float, metal::access::write> reflectance [[texture(0)]],
    metal::texture2d<float, metal::access::write> height_slope_coverage [[texture(1)]],
    metal::texture2d<float, metal::access::write> ink_transmission_roughness [[texture(2)]],
    metal::texture2d_array<float, metal::access::sample> impressions [[texture(3)]],
    metal::texture2d<float, metal::access::read> inks [[texture(4)]],
    metal::texture2d<float, metal::access::sample> tooth_relief [[texture(5)]],
    metal::texture2d<float, metal::access::sample> ink_relief [[texture(6)]],
    metal::texture2d<float, metal::access::read> lamp [[texture(7)]],
    const device Print_process& process [[buffer(0)]],
    constant Paper_sheet& sheet [[buffer(2)]]) {
    const uint2 at = grid_position();
    const Printed_surface surface = sample_printed_surface(at, texture_extent(reflectance), impressions, inks, tooth_relief, ink_relief, lamp, process, sheet);
    reflectance.write(float4(surface.color, surface.opacity), at);
    height_slope_coverage.write(float4(surface.height, surface.slope, surface.opacity), at);
    ink_transmission_roughness.write(float4(surface.ink_transmission, surface.roughness), at);
}
