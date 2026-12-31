#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/grid.h"
#include "graphics/shading/textures.h"

#include "flow.h"
#include "frame.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Exchange {
    int3 lower;
    int3 upper;
    float carried;
    float spread;
    float interior;
};

struct Transport {
    Grid fine;
    Flow flow;
    Heaviness heaviness;
    metal::texture3d<float, metal::access::read> provisional;
    metal::texture3d<float, metal::access::read> pressure;
    float interval;
    float diffusion;

    [[gnu::always_inline]] static auto of(constant simulation_fluid_frame& step,
        const Grid fine,
        const metal::texture3d<float> velocity,
        const metal::texture3d<float> faces,
        const metal::texture3d<float, metal::access::read> provisional,
        const metal::texture3d<float, metal::access::read> pressure,
        const metal::texture3d<float, metal::access::read> loads) -> Transport {
        const Moment moment = Moment::of(step, velocity, velocity, faces);
        const float interval = step.interval / float(step.parts);
        return {fine, moment.flow, moment.heaviness(loads), provisional, pressure, interval, interval * step.numbers.fluid.diffusivity};
    }

    auto position(const float3 place) const -> float3 { return place * float3(flow.grid.cells) / float3(fine.cells); }

    auto opened(const int3 cell) const -> bool { return flow.open(position(float3(cell) + 0.5F)) > 0.0F; }

    static auto aperture(const Grid& fine, const Flow& flow, const float3 place, const uint axis) -> float {
        const float3 shift = 0.5F * float3(axis_unit(axis));
        const float3 face = place * float3(flow.grid.cells) / float3(fine.cells);
        return metal::is_null_texture(flow.faces) ? 1.0F : metal::saturate(flow.faces.sample(tile_linear, flow.grid.coordinate(face + shift))[axis]);
    }

    auto boundary(const int3 cell, const uint axis) const -> Exchange {
        const int3 upper = fine.around(cell);
        const int3 lower = fine.around(cell - axis_unit(axis));
        const bool below = fine.holds(lower);
        const bool above = fine.holds(upper);
        const bool joined = fine.cells[axis] > 1 && (below ? opened(lower) : fine.open_below[axis]) && (above ? opened(upper) : fine.open_above[axis]);
        const auto exchange = [&] {
            const float3 shift = 0.5F * float3(axis_unit(axis));
            const float3 place = position(float3(upper) + 0.5F - shift);
            const float share = above ? aperture(fine, flow, float3(upper) + 0.5F - shift, axis) : 1.0F;
            const auto outlet = [&] {
                const int3 at = metal::min(metal::max(int3(metal::floor(place - shift)), int3(0)), flow.grid.cells - 1);
                return provisional.read(uint3(at))[axis] + heaviness.yielding(heaviness.surplus(at)) * 2.0F * pressure.read(uint3(at)).r / flow.grid.spacing[axis];
            };
            const float carried = share * interval * (above ? flow.component(place, axis) : outlet()) / fine.spacing[axis];
            return Exchange{lower, upper, carried, share * diffusion / (fine.spacing[axis] * fine.spacing[axis]), below && above ? share : 0.0F};
        };
        return joined ? exchange() : Exchange{lower, upper, 0.0F, 0.0F, 0.0F};
    }

    auto lost(const int3 cell) const -> float {
        const auto outward = [&](const Exchange met, const float direction) { return metal::max(direction * met.carried, 0.0F) + met.spread; };
        const auto along = [&](const uint axis) { return outward(boundary(cell, axis), -1.0F) + outward(boundary(cell + axis_unit(axis), axis), 1.0F); };
        return metal::dot(along_axes(along), 1.0F);
    }
};

#endif
