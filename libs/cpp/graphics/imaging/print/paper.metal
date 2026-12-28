#include <metal_stdlib>

#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "halftones.h"
#include "inks.h"
#include "paper.h"
#include "processes.h"
#include "tearing.h"

constant uint scattered_down [[function_constant(sheet_scatter_constant_down)]];

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant float3 tar_absorption(0.04F, 0.16F, 1.0F);
constexpr constant float3 char_absorption(1.0F, 1.0F, 1.5F);

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RIPS]

struct Line_place {
    float2 point;
    float2 heading;
};

struct Drawn_line {
    const device Rip_point* points;
    uint edges;

    auto place(const uint index) const -> float2 { return float2(points[index].place); }

    auto edge(const uint index) const -> metal::float2x2 { return metal::float2x2(place(index), place(index + 1U) - place(index)); }

    auto measured() const -> float2 {
        return fold(Steps<tearing_limit_points>(edges), float2(0.0F), [&](const uint index, const float2 held) {
            const metal::float2x2 along = edge(index);
            return held + float2(metal::length(along[1]), wedge(along[0], along[0] + along[1]));
        });
    }

    auto at(const float walked) const -> Line_place {
        struct Reached {
            float passed;
            Line_place place;
        };

        return fold(Steps<tearing_limit_points>(edges), Reached{0.0F, {place(0U), float2(1.0F, 0.0F)}}, [&](const uint index, const Reached held) {
            const metal::float2x2 along = edge(index);
            const float span = metal::length(along[1]);
            const float inside = walked - held.passed;
            return Reached{held.passed + span, inside >= 0.0F && span > 0.0F ? Line_place{along[0] + along[1] * metal::saturate(inside / span), along[1] / span} : held.place};
        }).place;
    }
};

struct Rip_tip {
    float2 point;
    float walked;
    bool stopped;
    float2 low;
    float2 high;
};

// --- [SURFACE]

struct Sheet_face {
    float3 color;
    float3 emitted MEANING("Part of that color its inks give off");
    float height;
    float2 slope;
    float3 specular;
    float mirrored;
    float roughness;
    float3 transmitted;
    float opacity;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto laid_on(const Sheet_face face, const Fastened held) -> Sheet_face {
    const float hides = held.color.a * held.held;
    const float3 tint = metal::mix(float3(1.0F), held.color.rgb, held.held);
    const float wire = held.metal * held.held;
    return {
        metal::mix(face.color * tint, held.color.rgb, hides) * (1.0F - wire),
        face.emitted * tint * ((1.0F - hides) * (1.0F - wire)),
        face.height + held.height * held.held,
        metal::mix(face.slope, 0.4F * face.slope + held.slope, held.held),
        metal::mix(face.specular, held.color.rgb, wire),
        metal::mix(face.mirrored, 1.0F, wire),
        metal::mix(face.roughness, held.roughness, held.held),
        face.transmitted * tint * (1.0F - hides),
        metal::max(face.opacity, held.held)
    };
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [RIPS]

[[kernel]] void imaging_rip_paths(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device Print_process& process [[buffer(0)]], const device Paper_sheet& sheet [[buffer(2)]]) {
    constexpr float ahead = 6.0F;
    constexpr float closing = 16.0F;
    const uint row = grid_position().y;
    const Paper_rows rows{&sheet};
    const Paper_rip rip = rows.rips()[row];
    const float2 grain = bearing(process.stock.grain);
    const float fiber = process.stock.fiber;
    const uint field = branch(seeded(sheet.seed), 32U + row);
    const Drawn_line line{rows.points() + rip.first, metal::max(rip.count, 1U) - 1U};
    const float2 measure = line.measured();
    const float stride = measure.x / float(rip_table_steps - 1U);
    const float2 first = line.place(0U);
    const bool closed = metal::distance(first, line.place(line.edges)) <= 0.02F * measure.x;

    const auto fastened_at = [&](const float2 point) {
        return fold(Steps<tearing_limit_fasteners>(sheet.fastener_count), false, [&](const uint index, const bool held) {
            const Paper_fastener fastener = rows.fasteners()[index];
            return held || fastener_distance(fastener, point) < 0.0F;
        });
    };
    const auto stepped = [&](const uint index, const Rip_tip tip) {
        const float walked = stride * float(index + 1U);
        const Line_place drawn = line.at(walked);
        const float2 pull = drawn.point + ahead * stride * drawn.heading - tip.point;
        const float2 aim = safe_normalize(pull);
        const float2 toward = metal::dot(aim, grain) < 0.0F ? -grain : grain;
        const float flocs = gradient_noise(tip.point / rip.straying, branch(field, 0U));
        const float strands = gradient_noise(tip.point / metal::max(4.0F * fiber, stride), branch(field, 1U));
        const float strayed = metal::saturate(metal::distance(tip.point, drawn.point) / rip.straying);
        const float caught = metal::saturate(rip.following * (1.0F + 0.5F * flocs) * (1.0F - strayed * strayed));
        const float2 heading = safe_normalize(metal::mix(aim, toward, caught) + 0.35F * strands * float2(-aim.y, aim.x));
        const float pace = metal::clamp(metal::length(pull) / (ahead * stride), 0.5F, 2.0F);
        const float2 moved = tip.point + stride * pace * heading;
        const float eased = closed ? metal::saturate(float(rip_table_steps - 2U - index) / closing) : 1.0F;
        const float2 next = metal::mix(drawn.point, moved, eased);
        const bool stopped = tip.stopped || (rip.action == rip_action_opened && fastened_at(next));
        const float2 point = stopped ? tip.point : next;
        const float length = stopped ? tip.walked : walked;
        const float2 low = metal::min(tip.low, point);
        const float2 high = metal::max(tip.high, point);
        const uint place = index + 1U;
        output.write(float4(point, length, 0.0F), uint2(place, row));

        const bool last = place + 1U == rip_table_steps;
        const bool turned = place % rip_table_run == 0U;
        turned || last ? output.write(float4(0.5F * (low + high), 0.5F * metal::distance(low, high), 0.0F), uint2(rip_table_steps + (place - 1U) / rip_table_run, row)) : void();
        return Rip_tip{point, length, stopped, turned ? point : low, turned ? point : high};
    };
    output.write(float4(first, 0.0F, 0.0F), uint2(0U, row));
    const Rip_tip end = fold(Steps<rip_table_steps - 1U>(), Rip_tip{first, 0.0F, false, first, first}, stepped);
    output.write(
        float4(end.walked, closed ? metal::copysign(1.0F, measure.y) : -1.0F, float(least(edge_depths(float2(sheet.size), first)) > rip.straying), 0.0F), uint2(rip_table_steps + rip_table_runs, row));
}

// --- [FORM]

[[kernel]] void imaging_sheet_form(metal::texture2d<float, metal::access::write> form [[texture(0)]],
    metal::texture2d<float, metal::access::write> place [[texture(1)]],
    metal::texture2d<float, metal::access::write> stain [[texture(2)]],
    metal::texture2d<float, metal::access::read> paths [[texture(3)]],
    const device Print_process& process [[buffer(0)]],
    const device Paper_sheet& sheet [[buffer(2)]]) {
    const uint2 position = grid_position();
    const float texel = process.texel_size;
    const Paper_stock stock = process.stock;
    const float2 pixel = Sheet_window{float2(process.center), float2(texture_extent(form)) * texel}.place(position, texel);
    const Sheet_form formed = sheet_form(Paper_rows{&sheet}, paths, stock, pixel, texel);
    form.write(float4(formed.height, formed.slope, shape_coverage(-formed.inside, texel)), position);
    write_bound(place, float4(formed.shift, formed.bare, formed.face * metal::max(formed.left, 0x1p-8F)), position);
    write_bound(stain, float4(formed.browning, formed.tar, formed.charred, formed.water), position);
}

// --- [SCATTERED_LIGHT]

[[kernel]] void imaging_sheet_scatter(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> films [[texture(1)]],
    const device Print_process& process [[buffer(0)]]) {
    constexpr uint most = 24U;
    const uint3 position = grid_index();
    const float2 extent = float2(texture_extent(output));
    const float deviation = process.stock.spread / process.texel_size;
    const float reach = 3.0F * deviation;
    const Steps<most> steps(metal::max(metal::ceil(0.5F * reach), 1.0F));
    const float stride = reach / float(steps.count);
    const float2 axis = (scattered_down != 0U ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F)) / extent;
    const float2 uv = shading::sample_position(position.xy) / extent;
    const metal::float2x4 sum = fold(steps, metal::float2x4(0.0F), [&](const uint tap, const metal::float2x4 held) {
        const float offset = (float(tap) + 0.5F) * stride;
        const float weight = metal::exp(-0.5F * metal::pow(offset / deviation, 2.0F));
        const float4 pair = films.sample(smooth, uv + offset * axis, position.z) + films.sample(smooth, uv - offset * axis, position.z);
        return held + metal::float2x4(weight * pair, float4(2.0F * weight));
    });
    output.write(sum[0] / sum[1], position.xy, position.z);
}

// --- [SURFACE]

[[kernel]] void imaging_sheet_surface(metal::texture2d<float, metal::access::write> reflectance [[texture(0)]],
    metal::texture2d<float, metal::access::write> relief [[texture(1)]],
    metal::texture2d<float, metal::access::write> specular [[texture(2)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(3)]],
    metal::texture2d<float, metal::access::write> passed [[texture(4)]],
    metal::texture2d<float, metal::access::write> emission [[texture(5)]],
    metal::texture2d<float, metal::access::read> form [[texture(6)]],
    metal::texture2d<float, metal::access::read> place [[texture(7)]],
    metal::texture2d<float, metal::access::read> stain [[texture(8)]],
    metal::texture2d_array<float, metal::access::sample> impressions [[texture(9)]],
    metal::texture2d_array<float, metal::access::sample> scattered [[texture(10)]],
    metal::texture2d<float, metal::access::read> inks [[texture(11)]],
    metal::texture2d<float, metal::access::sample> tooth_relief [[texture(12)]],
    metal::texture2d<float, metal::access::sample> ink_relief [[texture(13)]],
    metal::texture2d<float, metal::access::read> lamp [[texture(14)]],
    metal::texture2d<float, metal::access::read> beneath [[texture(15)]],
    metal::texture2d<float, metal::access::read> beneath_relief [[texture(16)]],
    metal::texture2d<float, metal::access::sample> back [[texture(17)]],
    const device Print_process& process [[buffer(0)]],
    const device Paper_sheet& sheet [[buffer(2)]]) {
    const uint2 position = grid_position();
    const Paper_stock stock = process.stock;
    const Paper_rows rows{&sheet};
    const float texel = process.texel_size;
    const float2 center(process.center);
    const uint groups = print_groups(process);
    const uint field = seeded(sheet.seed);
    const float2 pixel = Sheet_window{center, float2(texture_extent(reflectance)) * texel}.place(position, texel);

    const float4 shape = form.read(position);
    const float4 origin = place.read(position);
    const float4 dose = stain.read(position);
    const float2 point = pixel + origin.xy;
    const bool front = origin.w > 0.0F;
    const float kept = (1.0F - origin.z) * (front ? 1.0F : sheet.duplex);

    const Sheet_window printed{center, float2(texture_extent(impressions)) * texel};
    const auto films_at = [&](const metal::texture2d_array<float, metal::access::sample> films, const float2 at, const uint group) { return plate_films(films, smooth, printed(at), group, groups); };
    const float3 washed = carried_away(rows, point, texel, branch(field, 5U));
    const auto looked = [&](const metal::texture2d_array<float, metal::access::sample> films, const uint group) {
        const Plate_films own = films_at(films, point, group);
        const auto bled = [&] {
            constexpr uint taps = 6U;
            const auto lifts = [&](const uint lane) { return 4U * group + lane < process.count ? print_plates(process)[4U * group + lane].ink.solubility : 0.0F; };
            const float4 lifted = float4(lifts(0U), lifts(1U), lifts(2U), lifts(3U)) * washed.z;
            const Plate_films carried = fold(Steps<taps>(), Plate_films{}, [&](const uint tap, const Plate_films held) {
                const float share = (float(tap) + 0.5F) / float(taps);
                return held + films_at(films, point - share * washed.xy, group) * (2.0F * (1.0F - share) / float(taps));
            });
            return Plate_films{metal::max(own.share * (1.0F - 0.3F * lifted), lifted * carried.share), own.film * (1.0F - lifted) + lifted * carried.film};
        };
        return (washed.z > 0.0F ? bled() : own) * kept;
    };
    const auto look = [&](const uint group) {
        const Plate_films near = looked(impressions, group);
        return Print_place{near, metal::is_null_texture(scattered) ? near : looked(scattered, group)};
    };

    const bool measured = !metal::is_null_texture(tooth_relief) && !stock.tooth.pictured();
    const auto raised_at = [&](const float2 step) {
        const float2 at = point + step * texel;
        const auto carried = [&](const metal::texture2d<float, metal::access::sample> height) {
            return metal::is_null_texture(height) ? 0.0F : height.sample(smooth, Sheet_window{center, float2(texture_extent(height)) * texel}(at)).r;
        };
        return float2(measured ? carried(tooth_relief) : 0.0F, kept * carried(ink_relief));
    };
    const float pressed = plate_marked(sheet.plate_mark, point).w * rubbed(sheet.rubbing, point, texel, branch(field, 3U)).w;
    const Dual<2> tooth = measured ? Dual<2>() : tooth_of(stock, tooth_relief, point, texel, process.paper).seen;
    const float2 fine(pressed, 1.0F);
    const float2 across = (raised_at(float2(1.0F, 0.0F)) - raised_at(float2(-1.0F, 0.0F))) / (2.0F * texel);
    const float2 down = (raised_at(float2(0.0F, 1.0F)) - raised_at(float2(0.0F, -1.0F))) / (2.0F * texel);
    const bool stacked = !metal::is_null_texture(beneath);
    const float4 below = stacked ? beneath.read(position) : float4(0.0F);
    const float4 under = metal::is_null_texture(beneath_relief) ? float4(0.0F) : beneath_relief.read(position);

    const Film_variation clouds{stock.formation, stock.formation_size, stock.formation_size, 0.0F};
    const auto molded = [&] {
        const auto wires = with<&Paper_stock::tooth>(stock, with<&paper_tooth::height>(stock.tooth, 0.0F));
        return tooth_of(wires, tooth_relief, point, texel, process.paper).seen.value / caliper(stock);
    };
    const float thickened = stock.tooth.mark > 0.0F ? molded() : 0.0F;
    const float mass = metal::max(1.0F + stock.formation * varied(clouds, point, texel, branch(field, 13U)) + thickened, 0.0F) * metal::abs(origin.w);
    const Band_spectrum aged = Band_spectrum::reflecting(float3(sheet.age.color)).mapped([](const float4 seen) { return kubelka_munk_ratio(seen); });
    const Paper_body dry = sheet_body(stock).stained(aged, dose.x).stained(Band_spectrum::reflecting(tar_absorption), dose.y).stained(Band_spectrum::reflecting(char_absorption), dose.z).thinned(mass);
    constexpr float cellulose_index = 1.53F;
    constexpr float water_index = 1.333F;
    const Paper_body body{dry.absorption, dry.scattering * Band_spectrum(metal::mix(1.0F, scattering_ratio(cellulose_index, 1.0F, water_index), dose.w))};
    const Band_spectrum pile = sheet_bands(stock);
    const float2 turned = float2(-1.0F, 1.0F);
    const auto repeated = [&] {
        return 1.0F - sheet.duplex * metal::saturate(fold(Steps<(plate_limit_count + 3U) / 4U>(groups), 0.0F, [&](const uint group, const float held) {
            return held + metal::dot(films_at(impressions, turned * point, group).share, float4(1.0F));
        }));
    };
    const auto printed_behind = [&] { return Band_spectrum::reflecting(back.sample(smooth, Sheet_window{turned * center, float2(texture_extent(back)) * texel}(turned * point)).rgb); };
    const Band_spectrum behind = !metal::is_null_texture(back) ? printed_behind() : Band_spectrum(sheet.duplex > 0.0F && front ? repeated() : 1.0F);
    const Band_spectrum twice = behind * behind;
    const Band_spectrum ground = (stacked ? Band_spectrum::reflecting(below.rgb) * Band_spectrum(below.a) : pile) * Band_spectrum(sheet.contact) * (front ? twice : Band_spectrum(1.0F));

    const Print_face face = print_face(process, inks, look);
    const Lamp_response seen{lamp, inks, metal::min(process.count, uint(plate_limit_count))};
    const Lamp_light light = seen(
        printed_reflectance(body.reflected(ground) * (front ? Band_spectrum(1.0F) : twice), face.light),
        [&](const uint plate) { return looked(impressions, plate / 4U)[plate % 4U]; },
        !metal::is_null_texture(emission));
    const Band_spectrum once = face.light.passed.mapped([](const float4 returned) { return metal::sqrt(metal::saturate(returned)); });
    const float binder = dielectric_fresnel(1.0F, print_binder_index);
    const float caliper_here = caliper(stock) * metal::abs(origin.w);
    const Sheet_face bare_face{
        light.color * (1.0F - face.mirrored),
        light.emission.rgb * (1.0F - face.mirrored),
        shape.x + metal::dot(raised_at(float2(0.0F)), fine) + pressed * tooth.value + caliper_here + sheet.contact * under.x,
        shape.yz + float2(metal::dot(across, fine), metal::dot(down, fine)) + pressed * tooth.slope + sheet.contact * under.yz,
        binder * (1.0F - face.mirrored) + face.facing,
        face.mirrored,
        metal::max(metal::mix(face.roughness, face.scatter, face.mirrored) * metal::mix(0.65F, 1.0F, pressed), 0.02F),
        (body.passed() * once * behind).color(),
        shape.w
    };
    const float whole = shape.w + below.a * (1.0F - shape.w);
    const float share = safe_div(shape.w, whole);
    const Sheet_face laid{
        metal::mix(below.rgb, bare_face.color, share),
        bare_face.emitted * share,
        metal::mix(under.x, bare_face.height, share),
        metal::mix(under.yz, bare_face.slope, share),
        metal::mix(float3(binder), bare_face.specular, share),
        bare_face.mirrored * share,
        metal::mix(stock.roughness, bare_face.roughness, share),
        bare_face.transmitted * share,
        whole
    };
    const Sheet_face finished = fold(Steps<tearing_limit_fasteners>(sheet.fastener_count), laid, [&](const uint index, const Sheet_face held) {
        const Paper_fastener fastener = rows.fasteners()[index];
        const Fastened over = fastened(fastener, pixel, texel, branch(field, 64U + index));
        return over.held > 0.0F ? laid_on(held, over) : held;
    });
    reflectance.write(float4(finished.color, finished.opacity), position);
    write_bound(relief, float4(finished.height, finished.slope, finished.opacity), position);
    write_bound(specular, float4(finished.specular, finished.roughness), position);
    write_bound(transmission, float4(finished.transmitted, finished.mirrored), position);
    write_bound(passed, float4(once.color(), 1.0F), position);
    write_bound(emission, float4(finished.emitted, light.emission.a), position);
}

// --- [LIGHT]

[[kernel]] void imaging_sheet_light(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> reflectance [[texture(1)]],
    metal::texture2d<float, metal::access::read> relief [[texture(2)]],
    metal::texture2d<float, metal::access::read> specular [[texture(3)]],
    metal::texture2d<float, metal::access::read> transmission [[texture(4)]],
    constant Imaging_sheet_light& lighting [[buffer(0)]]) {
    constexpr uint steps = 32U;
    constexpr float sharpest = 0.01F;
    const uint2 position = grid_position();
    const uint2 place = position + (texture_extent(relief) - texture_extent(output)) / 2U;
    const Sheet_light light = lighting.light;
    const float4 color = reflectance.read(place);
    const float4 shape = relief.read(place);
    const float4 mirror = specular.read(place);
    const float4 through = transmission.read(place);

    const float3 lamp = light.direction();
    const float level = metal::length(lamp.xy);
    const float elevation = metal::precise::atan2(lamp.z, level);
    const auto shadowed = [&] {
        const float reach = lighting.highest * level / (lamp.z * lighting.texel_size);
        const float2 toward = lamp.xy / level;
        const float steepest = fold(Steps<steps>(metal::ceil(reach)), 0.0F, [&](const uint step, const float held) {
            const float share = (float(step) + 1.0F) / float(steps);
            const float distance = metal::max(reach * share * share, float(step) + 1.0F);
            const float4 there = relief.read(uint2(metal::clamp(int2(metal::rint(float2(place) + toward * distance)), int2(0), int2(texture_extent(relief)) - 1)));
            return metal::max(held, there.w * (there.x - shape.x) / (distance * lighting.texel_size));
        });
        const float width = metal::max(0.5F * light.spread, sharpest);
        return normal_survival((metal::atan(steepest) - elevation) / width) / normal_survival(-elevation / width);
    };
    const float lit = level > 0.0F && light.ambient < 1.0F && lighting.highest > 0.0F ? shadowed() : 1.0F;
    const auto facing = [&](const float cosine) { return fresnel_schlick(cosine, mirror.rgb); };
    const float2 slope = shape.yz;
    const float3 seen = color.rgb * light.shade(slope, lit) + lit * light.highlight(slope, mirror.a, facing) + light.ambient * through.a * mirror.rgb + light.behind * through.rgb;
    output.write(premultiply(float4(seen, color.a)), position);
}
