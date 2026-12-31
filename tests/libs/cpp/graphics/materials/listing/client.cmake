# --- [PATHS] ----------------------------------------------------------------------------

set(root "${CMAKE_CURRENT_BINARY_DIR}/coat package")

# --- [FIXTURES] -------------------------------------------------------------------------

file(
    CONFIGURE
    OUTPUT "${root}/studio/coat.h"
    CONTENT
        [[#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "studio/grain.h"

typedef struct studio_coat {
    studio_grain grain MEANING("What it is made of");
    simd_half4 tint COLOR("Color of the coat");
} studio_coat;
]]
    @ONLY
)
file(
    CONFIGURE
    OUTPUT "${root}/studio/grain.h"
    CONTENT
        [[#pragma once

#include "data/parameters/parameter.h"

typedef struct studio_grain {
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Size of a grain") USUAL(0.0001F, 0.001F);
} studio_grain;
]]
    @ONLY
)
file(
    CONFIGURE
    OUTPUT "${root}/studio/coat.json"
    CONTENT
        [[{ "studio_coat": { "lime": { "grain": { "size": 0.0005 }, "tint": [0.75, 0.5, 0.25, 1] } } }
]]
    @ONLY
)
file(
    CONFIGURE
    OUTPUT "${root}/coat.c"
    CONTENT
        [[#include "studio/presets.h"

int main(void) { return studio_coat_lime.grain.size > 0.0F && studio_coat_lime.tint.x > studio_coat_lime.tint.y ? 0 : 1; }
]]
    @ONLY
)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(coat "${root}/coat.c")
target_sources(coat PUBLIC FILE_SET HEADERS BASE_DIRS "${root}" FILES "${root}/studio/coat.h" "${root}/studio/grain.h")
target_link_libraries(coat PRIVATE ${imported})
target_listing(coat studio)

# --- [TESTS] ----------------------------------------------------------------------------

add_test(NAME listing COMMAND coat)
