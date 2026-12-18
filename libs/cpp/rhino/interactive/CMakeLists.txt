if(NOT TARGET rasm-rhino-values)
    return()
endif()

project(rasm-rhino-interactive LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/.config/cmake/metallib.cmake")
find_library(metal_framework Metal NO_CACHE REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_subsystem(
    rasm-rhino-interactive
    rasm-rhino-viewport
    rasm-shading
    rasm-vector-shaders
    Boost::scope
    "${metal_framework}"
)
target_metallib(rasm-rhino-interactive DEFINITION EFFECTS_METALLIB SOURCES scene/effects.metal INCLUDE_TARGETS rasm-shading rasm-vector-shaders)
