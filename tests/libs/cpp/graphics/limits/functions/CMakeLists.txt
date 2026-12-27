project(rasm-function-limits-tests LANGUAGES CXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-function-limits-tests functions_test.cpp)
target_sources(rasm-function-limits-tests PRIVATE FILE_SET HEADERS FILES functions.hpp)
target_link_libraries(rasm-function-limits-tests PRIVATE rasm-shading)
target_metal_sources(
    rasm-function-limits-tests
    SOURCES functions.cpp
    DEPENDS "${CMAKE_SOURCE_DIR}/libs/cpp/graphics/materials/lit_texel.h"
    INCLUDES "${CMAKE_SOURCE_DIR}/libs/cpp" "${CMAKE_CURRENT_SOURCE_DIR}"
)
catch2_suite(rasm-function-limits-tests TIMEOUT 60)
