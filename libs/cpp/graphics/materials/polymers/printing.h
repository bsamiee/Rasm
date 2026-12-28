#pragma once

#include "compounds.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/ridges.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_ringing {
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Rise of the first ripple after a corner, 0 for none") USUAL(0.0F, 0.00004F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance the nozzle travels while the frame swings once") USUAL(0.001F, 0.004F);
    float decay PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance over which the ripples shrink to 0.37") USUAL(0.002F, 0.01F);
} material_ringing;

typedef struct ROLE(finish, 0.02F) material_printing {
    float layer PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of a layer, 0 for none") USUAL(0.00002F, 0.0008F);
    float incline PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle of the face from the bed, 0 showing the last layer alone and a right angle the sides of all") USUAL(0.1F, 1.5708F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction layers, and the beads of a last layer, run in");
    float bulge PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Swell of a layer's side over half its height") USUAL(0.02F, 0.5F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of a bead of filament, 0 for a layer cured or melted whole") USUAL(0.0003F, 0.001F);
    float crown PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Rise of a bead's top over half its width") USUAL(0.02F, 0.3F);
    float cell PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Side of a light pixel that cured each layer, 0 for a nozzle or a laser") USUAL(0.00002F, 0.0001F);
    float facing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Turn of the face against the rows of those pixels, which steps along it unless they line up");
    float wobble PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Standard deviation of a layer from the wall") USUAL(0.0F, 0.00003F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance along a layer between departures, 0 for a straight one") USUAL(0.005F, 0.05F);
    float loop PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of a loop, which brings its start and its corner back, 0 where layers never start again");
    float seam PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height of the drop where a loop starts and ends, 0 for a hidden one") USUAL(0.0F, 0.0002F);
    float scatter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of that place between layers");
    material_ringing ringing;
    material_strands strings MEANING("Hairs a nozzle drew as it crossed a gap, none at a density of 0");
    material_marks grains MEANING("Grains of powder stuck to the melted face, standing out at a depth below 0, none at a share of 0");
    float sparkle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the facets that flash on those grains, 0 for none") USUAL(0.0F, 0.4F);
    material_marks stubs MEANING("Scars where the posts that held the part were snapped off, none at a share of 0");
    float paling PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light the torn plastic of a scar scatters over what the sound body does") USUAL(0.0F, 4.0F);
    uint32_t seed MEANING("Draw of the print");
    STAGE
#ifdef __METAL_VERSION__
    auto step() const -> float;
#endif
} material_printing;

#ifdef __METAL_VERSION__

struct Bead_course {
    float tread MEANING("Share of a course the top of its layer shows");
    float fall MEANING("Drop along that top over the length of a course");
    float swell MEANING("Rise of its rounded side over that length");

    auto feature() const -> float { return 1.0F; }

    auto integral(const float x) const -> float4 {
        const float top = metal::min(x, tread);
        const float slope = safe_div(-fall, tread);
        const float side = 1.0F - tread;
        const float v = metal::max(x - tread, 0.0F) / side;
        const float left = 1.0F - v;
        const float area = 0.5F * slope * top * top + side * v * (v * (0.5F * fall + swell * (2.0F - (4.0F / 3.0F) * v)) - fall);
        const float crossed = v * v * (0.5F + v * (0.25F * v - 2.0F / 3.0F));
        const float bent = v * v * v * (1.0F / 3.0F + v * (0.2F * v - 0.5F));
        const float power = slope * slope * top * top * top / 3.0F + side * (fall * fall * (1.0F - left * left * left) / 3.0F - 8.0F * swell * fall * crossed + 16.0F * swell * swell * bent);
        const bool lying = x < tread;
        return float4(area, power, lying ? slope * x : left * (4.0F * swell * v - fall), lying ? slope : (fall + 4.0F * swell * (1.0F - 2.0F * v)) / side);
    }

    auto steepness(const float x) const -> float {
        const float side = 1.0F - tread;
        const float v = metal::max(x - tread, 0.0F) / side;
        const float curved = v * (1.0F + v * ((4.0F / 3.0F) * v - 2.0F));
        return safe_div(fall * fall * metal::min(x, tread), tread * tread) + (fall * fall * v + 8.0F * swell * fall * v * (1.0F - v) + 16.0F * swell * swell * curved) / side;
    }

    auto bend(const float x) const -> float { return x < tread ? 0.0F : -8.0F * swell / ((1.0F - tread) * (1.0F - tread)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COURSES]

static inline auto coursed(const Dual<2> across, const float pitch, const float tread, const float fall, const float swell) -> Dual<2> {
    return Repeated<Profile<Bead_course>>{{{tread, fall / pitch, swell / pitch}}}(across / pitch) * pitch;
}

static inline auto terraced(const Dual<2> across, const float layer, const float incline, const float bulge) -> Dual<2> {
    constexpr float upright = 0x1p-5F;
    const float2 lie = bearing(incline);
    const bool stepped = lie.x > upright;
    return coursed(across, layer / lie.y, stepped ? lie.x * lie.x : 0.0F, stepped ? layer * lie.x : 0.0F, 0.5F * bulge * layer * lie.y);
}

// --- [LAYERS]

inline auto material_printing::step() const -> float {
    const float rise = metal::sin(incline);
    return rise > 0.0F ? layer / rise : width;
}

[[gnu::always_inline]] inline auto material_printing::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.site;
    const float pixel = at.footprint();
    const float stated = step();
    const Repeating_guide courses = straight_guide(at, turn, float2(loop, stated), held.period);
    const Strand_guide path = courses.path;
    const float lap = courses.step.x;
    const float pitch = courses.step.y;
    const auto layered = [&]() -> Dual<2> {
        const float beads = metal::rint(safe_div(pitch, width));
        return (incline > 0.0F ? terraced(path.across, layer * (pitch / stated), incline, bulge) : Dual<2>())
               + (beads >= 1.0F && crown > 0.0F ? coursed(path.across, pitch / beads, 0.0F, 0.0F, 0.5F * crown * width) : Dual<2>());
    };
    const auto strayed = [&]() -> Dual<2> {
        const auto offset = [&](const float line) {
            const uint name = as_type<uint>(courses.row(line));
            const auto strayed_off = [&] { return along(gradient_noise(pcg(uint3(name, seed, 1U)).x).repeating(held.period.length, reach)(at), at) * (wobble / noise_deviation); };
            const Dual<2> wandered = wobble * reach > 0.0F ? strayed_off() : Dual<2>();
            const auto dropped = [&] {
                const float start = scatter * normal_quantile(unit_draws(name, seed, 2U).x);
                return mound(path.along - start - metal::rint((path.along.value - start) / lap) * lap, metal::max(layer, 0.5F * width), pixel) * seam;
            };
            return seam * loop > 0.0F ? wandered + dropped() : wandered;
        };
        const Dual<2> across = path.across / pitch;
        const float line = metal::floor(across.value);
        const Dual<2> side = 2.0F * (across - line) - 1.0F;
        const float span = metal::length(across.slope);
        const Dual<2> share = span > 0.0F ? max(0.0F, abs(side) - 1.0F + span) * (0.5F / span) : Dual<2>();
        const Dual<2> own = offset(line);
        return (share.value > 0.0F ? mix(own, offset(line + metal::sign(side.value)), share) : own) * frequency_clamp(pixel / pitch);
    };
    const auto rung = [&] {
        const Dual<2> since = path.along - metal::floor(path.along.value / lap) * lap;
        const Dual<2> swing = exp(since * (-1.0F / ringing.decay)) * ringing.height;
        const float seen = frequency_clamp(pixel / ringing.wavelength);
        const float steep = math_tau * swing.value / ringing.wavelength;
        return swing * cospi(since * (2.0F / ringing.wavelength) - 0.5F) * seen + hidden(path.along, 0.5F * steep * steep, seen);
    };
    const auto pixelled = [&] {
        const float run = cell / metal::sin(facing);
        const Repeating_guide screen = straight_guide(at, turn, float2(run, 0.0F), held.period);
        return terraced(screen.path.along, cell * (screen.step.x / run), facing, 0.0F);
    };
    const auto grained = [&](const Surface_state so) {
        const float facets = sparkle > 0.0F ? grains.share / (grains.size * grains.size) : 0.0F;
        return so.with<&Surface_state::glint_density, &Surface_state::glint_roughness>(facets, sparkle).raised(grains.landed(at, turn).rise);
    };
    const auto snapped = [&](const Surface_state so) {
        const Impression torn = stubs.landed(at, turn);
        return so.with<&Surface_state::surface>(turbid(so.surface, float3(0.0F), paling * torn.pressed.value)).raised(torn.rise);
    };
    const auto strung = [&](const Surface_state so) { return so.raised(strings.relief(path)); };
    const Dual<2> built = (pitch > 0.0F ? layered() + strayed() : Dual<2>()) + (cell > 0.0F && facing > 0.0F ? pixelled() : Dual<2>()) + (loop * ringing.height > 0.0F ? rung() : Dual<2>());
    const Surface_state solid = held.raised(built);
    const Surface_state dusted = grains.active() ? grained(solid) : solid;
    const Surface_state freed = stubs.active() ? snapped(dusted) : dusted;
    return strings.active() ? strung(freed) : freed;
}

#endif
