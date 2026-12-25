project(rasm-vector-shaders VERSION 0.1.0 DESCRIPTION "Exact coverage, strokes, gradient paints, contours and distance fields of vector outlines" LANGUAGES C)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-shading)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-vector-shaders INTERFACE)
target_sources(
    rasm-vector-shaders
    INTERFACE
        FILE_SET HEADERS BASE_DIRS ../.. FILES contours.h paints.h paths.h
        FILE_SET kernels TYPE SOURCES BASE_DIRS ../.. FILES contours.metal distance.metal fill.metal outlines.metal paints.metal tiling.metal
        FILE_SET msl_headers TYPE HEADERS BASE_DIRS ../.. FILES bezier.h coverage.h strokes.h
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap VectorLayout.apinotes
)
target_link_libraries(rasm-vector-shaders INTERFACE ${package_dependencies})
