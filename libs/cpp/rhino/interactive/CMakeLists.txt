project(rasm-rhino-interactive LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/.config/cmake/metallib.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_subsystem(
    rasm-rhino-interactive
    PUBLIC
    rasm-rhino-viewport
    PRIVATE
    rasm-rhino-document
    rasm-effects-layouts
    rasm-shading
    rasm-vector-shaders
    Boost::scope
)
target_frameworks(rasm-rhino-interactive PRIVATE AppKit Foundation Metal)
target_metallib(rasm-rhino-interactive SOURCES scene/effects.metal INCLUDE_TARGETS rasm-effects-layouts rasm-shading rasm-vector-shaders EMBEDDED_IN scene/shaders.mm)
set_property(SOURCE scene/shaders.mm APPEND PROPERTY COMPILE_OPTIONS "--embed-dir=${CMAKE_RUNTIME_OUTPUT_DIRECTORY}")
