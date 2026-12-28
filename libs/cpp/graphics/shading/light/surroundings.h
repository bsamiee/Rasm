#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/lobes.h"

namespace shading {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Room, typename Lights>
struct Surroundings {
    Room room;
    Lights lamps;
    float3 point;

    template <typename Sparkle>
    auto arriving(const Mirror_lobe lobe, const Sparkle sparkle) const -> float3 {
        const Mirror_lobe shown = lobe.leaving();
        const float3 mirrored = shown.reflected([&](const Mirror_lobe look) { return room.arriving(look); });
        const float weight = sparkle(lobe.axis, lobe.slope());
        const auto flashed = [&] { return mirrored + (weight - 1.0F) * metal::fdim(mirrored, room.arriving(Mirror_lobe::lambertian(shown.axis))); };
        return (weight == 1.0F ? mirrored : flashed()) + lamps.arriving(point, lobe, sparkle);
    }

    auto fluoresced(const float3 normal, const fluorescence body) const -> float3 {
        return lamps.fluoresced(point, normal, body) + lamp_emitter{}.fluoresced(body, room.arriving(Mirror_lobe::lambertian(normal)));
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

    template <typename... Sparkle>
    auto arriving(const Mirror_lobe lobe, const Sparkle... sparkle) const -> float3 {
        const Foreground seen = front(lobe);
        return seen.radiance + contribution(seen.transmittance, [&] { return around.arriving(seen.lobe, sparkle...); });
    }

    auto fluoresced(const float3 normal, const fluorescence body) const -> float3 {
        const Foreground seen = front(Mirror_lobe::lambertian(normal));
        const float exciting = seen.transmittance.b;
        return lamp_emitter{}.fluoresced(body, seen.radiance) + contribution(float3(exciting), [&] { return around.fluoresced(seen.lobe.axis, body); });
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
