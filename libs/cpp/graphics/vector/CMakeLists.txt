project(rasm-vector-shaders VERSION 0.1.0 DESCRIPTION "GPU vector path ABI, quadratic Bezier math, and Metal 4.1 winding/fill shaders" LANGUAGES C)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-vector-shaders INTERFACE)
target_link_libraries(rasm-vector-shaders INTERFACE rasm-shading)
target_sources(rasm-vector-shaders INTERFACE FILE_SET HEADERS BASE_DIRS ../.. FILES vector.h)
target_sources(rasm-vector-shaders INTERFACE FILE_SET msl_headers TYPE HEADERS BASE_DIRS ../.. FILES bezier.h)
target_sources(rasm-vector-shaders INTERFACE FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap VectorLayout.apinotes)

install(TARGETS rasm-vector-shaders COMPONENT Development FILE_SET HEADERS FILE_SET msl_headers FILE_SET clang_module)
