#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/lobes.h"
#include "sources.h"

namespace shading {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Room, typename Lights>
struct Surroundings {
    Room room;
    Lights lamps;
    float3 point;

    template <typename Response>
    auto received(const Mirror_lobe lobe, const Response response, const fluorescence body = {}) const -> Received {
        const Mirror_lobe shown = lobe.leaving();
        const auto around = [&] {
            const float3 mirrored = shown.reflected([&](const Mirror_lobe look) { return room.arriving(look); });
            const float weight = response.flashing(lobe.axis, lobe.slope());
            const auto flashed = [&] { return mirrored + (weight - 1.0F) * metal::fdim(mirrored, room.arriving(Mirror_lobe::lambertian(shown.axis))); };
            return weight == 1.0F ? mirrored : flashed();
        };
        const bool glows = body.yield > 0.0F;
        const float3 surrounded = glows || metal::any(response.color != 0.0F) ? around() : float3(0.0F);
        const Received lit = lamps.received(point, lobe, response, body);
        return {response.color * surrounded + lit.radiance, (glows ? lamp_emitter{}.fluoresced(body, surrounded) : float3(0.0F)) + lit.glow};
    }
};

template <typename Room, typename Lights>
Surroundings(Room, Lights, float3) -> Surroundings<Room, Lights>;

// --- [OCCLUSION]

struct Foreground {
    Mirror_lobe lobe;
    float3 transmittance = float3(1.0F);
    float3 radiance = float3(0.0F);
};

template <typename Around, typename Front>
struct Occluded_surroundings {
    Around around;
    Front front;

    auto arriving(const Mirror_lobe lobe) const -> float3 {
        const Foreground seen = front(lobe);
        return seen.radiance + contribution(seen.transmittance, [&] { return around.arriving(seen.lobe); });
    }

    template <typename Response>
    auto received(const Mirror_lobe lobe, const Response response, const fluorescence body = {}) const -> Received {
        const Foreground seen = front(lobe);
        const auto passing = responding<Response::fewest>(
            seen.transmittance * response.color,
            response.metamerism,
            [&](const float3 axis, const float slope) { return response.flashing(axis, slope); },
            [&](const Incidence at) { return seen.transmittance * response(at); });
        const Received beyond = metal::any(seen.transmittance > 0.0F) ? around.received(seen.lobe, passing, body) : Received{float3(0.0F), float3(0.0F)};
        const float3 excited = body.yield > 0.0F ? lamp_emitter{}.fluoresced(body, seen.radiance) + seen.transmittance.b * beyond.glow : float3(0.0F);
        return {response.color * seen.radiance + beyond.radiance, excited};
    }
};

template <typename Around, typename Front>
Occluded_surroundings(Around, Front) -> Occluded_surroundings<Around, Front>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Around, typename Beneath>
static inline auto backed(const Around around, const float3 outward, const Beneath beneath) {
    return Occluded_surroundings{around, [=](const Mirror_lobe lobe) -> Foreground {
                                     const Mirror_lobe shown = lobe.leaving();
                                     return metal::dot(shown.axis, outward) < 0.0F ? Foreground{lobe, float3(0.0F), beneath(shown)} : Foreground{lobe};
                                 }};
}

}

#endif
