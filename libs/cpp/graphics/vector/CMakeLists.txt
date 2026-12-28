project(rasm-vector-shaders VERSION 0.1.0 DESCRIPTION "Exact coverage, strokes, gradient paints, contours and distance fields of vector outlines" LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-shading)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-vector-shaders STATIC paths.cpp)
set_property(TARGET rasm-vector-shaders PROPERTY CXX_VISIBILITY_PRESET default)
target_interface(rasm-vector-shaders)
target_link_libraries(rasm-vector-shaders PUBLIC ${package_dependencies})
