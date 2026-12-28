#pragma once

#import <Metal/MTLBuffer.h>
#import <Metal/MTLTexture.h>
#include <objc/objc.h>

#include <array>
#include <optional>

#include "data/outcomes/borrowed.hpp"
#include "domain.hpp"
#include "graphics/imaging/relief/erosion.h"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/materials/layouts/drawn.h"
#include "graphics/scheduling/transients.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Environment {
    explicit Environment(const material_environment& stated)
        : given{stated.given},
          relaxation{data::outcomes::borrowed(stated.passes.relaxation)},
          exposure{data::outcomes::borrowed(stated.passes.exposure)},
          weathering{data::outcomes::borrowed(stated.passes.weathering)},
          wash{data::outcomes::borrowed(stated.passes.wash)},
          grouping{data::outcomes::borrowed(stated.passes.grouping)},
          outline{data::outcomes::borrowed(stated.passes.outline)},
          finest{stated.passes.finest} {}

    material_given given;
    std::optional<Relief_relaxation> relaxation;
    std::optional<Relief_sky_view> exposure;
    std::optional<Relief_erosion> weathering;
    std::optional<material_wash> wash;
    std::optional<material_grouping> grouping;
    std::optional<material_outline> outline;
    float finest;
    id<MTLBuffer> _Nullable outlines{};
    id<MTLBuffer> _Nullable units{};

    auto samples() const -> std::array<id<MTLTexture> _Nullable, 10U>;

    auto hold(scheduling::Storing& storing) -> void;
};

struct Placement_maps {
    id<MTLTexture> _Nullable relief{};
    id<MTLTexture> _Nullable distances{};
    id<MTLTexture> _Nullable units{};
    id<MTLBuffer> _Nullable rows{};
    id<MTLBuffer> _Nullable stock{};
    id<MTLBuffer> _Nullable outlines{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto complete(const material_drawing& drawing) -> bool;

auto place(Recorder& recorder, const Environment& environment) -> Placement_maps;

auto placement_bytes(const Domain& domain, const Environment& environment) -> Held_bytes;

}

#pragma clang assume_nonnull end
