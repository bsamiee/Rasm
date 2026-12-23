if(NOT TARGET rasm-rhino-values)
    return()
endif()

project(rasm-rhino-interactive LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/.config/cmake/metallib.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_subsystem(
    rasm-rhino-interactive
    PRIVATE
    rasm-rhino-document
    rasm-rhino-viewport
    rasm-shading
    rasm-vector-shaders
    Boost::scope
)
target_frameworks(rasm-rhino-interactive PRIVATE AppKit Foundation Metal)
target_metallib(rasm-rhino-interactive DEFINITION EFFECTS_METALLIB SOURCES scene/effects.metal INCLUDE_TARGETS rasm-shading rasm-vector-shaders)
set_property(SOURCE scene/shaders.mm APPEND PROPERTY COMPILE_OPTIONS "--embed-dir=${CMAKE_RUNTIME_OUTPUT_DIRECTORY}")
