#include <metal_stdlib>

#include "callable.h"
#include "graphics/imaging/color/dither.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Dither {
    Quantized record;

    auto operator()(const Site at) const -> float4 {
        return map_unpremultiplied(at.color, [&](const float3 rgb) {
            const uint2 pixel = as_type<uint2>(int2(metal::floor(at.texel())));
            const auto light = [encoding = at.encoding](const float3 code) { return transfer_decoded(code, encoding); };
            return record(rgb, record.dither.threshold(pixel, at.image), light);
        });
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("dither", Dither);
INSTANTIATE_NAMED_EFFECT("image_dither", Dither);
