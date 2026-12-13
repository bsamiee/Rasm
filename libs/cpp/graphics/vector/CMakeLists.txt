project(rasm-vector-shaders VERSION 0.1.0 DESCRIPTION "GPU vector path ABI, quadratic Bezier math, and Metal 4.1 winding/fill shaders" LANGUAGES C)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-vector-shaders INTERFACE)
set(package_dependencies rasm-shading)
target_link_libraries(rasm-vector-shaders INTERFACE ${package_dependencies})
target_sources(
    rasm-vector-shaders
    INTERFACE
        FILE_SET HEADERS BASE_DIRS ../.. FILES vector.h
        FILE_SET kernels TYPE SOURCES BASE_DIRS ../.. FILES fill.metal winding.metal
        FILE_SET msl_headers TYPE HEADERS BASE_DIRS ../.. FILES bezier.h
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap VectorLayout.apinotes
)
