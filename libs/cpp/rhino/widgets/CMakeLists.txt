project(rasm-rhino-widgets LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/.config/cmake/metallib.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_subsystem(
    rasm-rhino-widgets
    PUBLIC
    rasm-rhino-viewport
    PRIVATE
    rasm-rhino-document
    rasm-effects-layouts
    rasm-shading
    rasm-vector-shaders
    Boost::scope
)
target_frameworks(rasm-rhino-widgets PRIVATE AppKit Foundation Metal)
target_metallib(rasm-rhino-widgets SOURCES drawing/effects.metal INCLUDE_TARGETS rasm-effects-layouts rasm-shading rasm-vector-shaders EMBEDDED_IN drawing/shaders.mm)
set_property(SOURCE drawing/shaders.mm APPEND PROPERTY COMPILE_OPTIONS "--embed-dir=${CMAKE_RUNTIME_OUTPUT_DIRECTORY}")
