project(rasm-test-meshes LANGUAGES CXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-test-meshes INTERFACE)
target_sources(rasm-test-meshes INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES solids.hpp)
target_link_libraries(rasm-test-meshes INTERFACE rasm-meshes)
