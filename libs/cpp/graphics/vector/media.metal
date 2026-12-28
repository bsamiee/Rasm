#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "media.h"
#include "outlines.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_page_heights(const metal::texture2d<float, metal::access::write> prepared [[texture(0)]], const metal::texture2d<float> picture [[texture(1)]]) {
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    constexpr uint taps = 4U;
    constexpr float gain = 16.0F;
    const uint2 pixel = grid_position();
    const float2 extent = float2(texture_extent(prepared));
    const auto height = [&](const float2 offset) { return picture.sample(tiled, (graphics::shading::sample_position(pixel) + offset) / extent).r; };
    const float middle = fold(Steps<taps * taps>(), 0.0F, [&](const uint index, const float sum) {
        return sum + picture.sample(tiled, (float2(uint2(index % taps, index / taps)) + 0.5F) / float(taps)).r;
    }) / float(taps * taps);
    const float raised = gain * (height(float2(0.0F)) - middle);
    const float2 slope = 0.5F * gain * central_difference(height, float2(0.0F), 1.0F);
    prepared.write(float4(raised, raised * raised, slope * slope), pixel);
}

[[kernel]] void vector_deposit(const metal::texture2d<float, metal::access::write> picture [[texture(0)]],
    const metal::texture2d<float, metal::access::write> deposits [[texture(1)]],
    const metal::texture2d<float, metal::access::write> contacts [[texture(2)]],
    const metal::texture2d<float> strokes [[texture(3)]],
    const metal::texture2d<float, metal::access::read> places [[texture(4)]],
    const metal::texture2d<float, metal::access::read> earlier [[texture(5)]],
    const metal::texture2d<float> heights [[texture(6)]],
    constant vector_medium& medium [[buffer(0)]],
    constant vector_page& page [[buffer(1)]],
    constant vector_deposit_request& request [[buffer(2)]],
    const device vector_pen_sample* const samples [[buffer(3)]]) {
    struct Hand {
        float pressure;
        float2 lean;
        float speed;
    };

    struct Laid {
        Deposit seen;
        Deposit handed;
        float4 contact;
    };

    constexpr metal::sampler lookup(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 pixel = grid_position();
    const float2 center = graphics::shading::sample_position(pixel);
    const uint2 extent = !metal::is_null_texture(picture) ? texture_extent(picture) : !metal::is_null_texture(deposits) ? texture_extent(deposits) : texture_extent(contacts);
    const float4 stroke = strokes.sample(lookup, center / float2(extent));
    const float coverage = metal::saturate(stroke.x);
    const bool placed_along = !metal::is_null_texture(places);
    const auto hand = [&](const float along) {
        const uint after = partition_point(1U, request.sample_count - 1U, [&](const uint index) { return samples[index].distance <= along; });
        const vector_pen_sample from = samples[after - 1U];
        const vector_pen_sample to = samples[after];
        const float way = to.distance - from.distance;
        const auto lean = [](const vector_pen_sample at) __attribute__((always_inline)) { return metal::cos(at.altitude) * bearing(at.azimuth); };
        const float share = metal::saturate(safe_div(along - from.distance, way));
        return Hand{metal::mix(from.pressure, to.pressure, share), metal::mix(lean(from), lean(to), share), to.time > from.time ? page.unit * way / (to.time - from.time) : medium.speed};
    };
    const vector_page sheet = page;
    const vector_medium given = medium;
    const vector_medium pen = placed_along ? given : with<&vector_medium::spending, &vector_medium::pool_reach, &vector_medium::rim>(given, 0.0F, 0.0F, 0.0F);
    const auto laid = [&] {
        const metal::float3x2 frame = transform(request.frame);
        const float unit = sheet.unit;
        const float pixels = 0.5F * unit * (metal::length(frame[0]) + metal::length(frame[1]));
        const float2 drawn = frame * float3(center, 1.0F);
        const Page_place ground{unit * drawn, unit * metal::float2x2(frame[0], frame[1])};
        const auto spaced = [&](const float2 view, const float2 drawing) { return float3(sheet.space == vector_page_space_view ? view : drawing, 0.0F); };
        const Page_place flat = sheet.at(spaced(center, drawn), spaced(float2(1.0F, 0.0F), frame[0]), spaced(float2(0.0F, 1.0F), frame[1]));
        const float4 place = placed_along ? places.read(pixel) : float4(drawn, INFINITY, 0.0F);
        const float3 reach = float3(unit, placed_along ? float2(pixels) : float2(unit)) * place.xyz;
        const Hand held = placed_along && request.sample_count > 1U ? hand(place.x) : Hand{stroke.y, stroke.zw, pen.speed};
        const Pen_place at{ground, reach.x, unit * request.length - reach.x, reach.y, reach.z, place.w, held.pressure, held.lean, held.speed};
        const Deposit seen = pen.laid(sheet, at, flat, request.stroke, heights).covering(coverage);
        const float2 toward = ground.onto(flat, bearing(place.w));
        return Laid{
            seen, pen.water > 0.0F ? pen.deposit(at, Paper_relief{}).covering(coverage) : seen, float4(reach.x, safe_div(reach.y, reach.z), held.pressure, metal::precise::atan2(toward.y, toward.x))
        };
    };
    const Laid added = coverage > 0.0F ? laid() : Laid{Deposit{}, Deposit{}, float4(0.0F)};
    const Deposit before = Deposit::of(read_or(earlier, pixel, float4(0.0F)));
    const float hidden = pen.hidden(before);
    write_bound(picture, premultiply(float4(request.color), safe_div(pen.hidden(added.seen.over(before)) - hidden, 1.0F - hidden)), pixel);
    write_bound(deposits, added.handed.over(before).stored(), pixel);
    write_bound(contacts, added.contact, pixel);
}
