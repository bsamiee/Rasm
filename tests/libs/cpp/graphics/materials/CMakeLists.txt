project(rasm-material-shaders-tests LANGUAGES CXX OBJCXX)

# --- [PATHS] ----------------------------------------------------------------------------

set(support "${CMAKE_SOURCE_DIR}/tests/support/cpp")

# --- [SUPPORT] --------------------------------------------------------------------------

add_library(rasm-test-material STATIC "${support}/metal/appearance.cpp" "${support}/metal/bakery.mm" "${support}/metal/photograph.mm")
target_sources(
    rasm-test-material
    PUBLIC FILE_SET HEADERS BASE_DIRS "${support}" FILES "${support}/metal/appearance.hpp" "${support}/metal/bakery.hpp" "${support}/metal/photograph.hpp"
)
target_link_libraries(rasm-test-material PUBLIC rasm-material-shaders rasm-scheduling rasm-test-metal-compute)
target_compile_definitions(rasm-test-material PUBLIC "MATERIAL_SHADERS=\"$<TARGET_FILE_DIR:rasm-material-shaders>/rasm-material-shaders.metallib\"")
target_frameworks(rasm-test-material PRIVATE ImageIO)
add_dependencies(rasm-test-material rasm-material-shaders_metallib rasm-material-shaders_listing)

add_executable(material-sheet "${support}/metal/sheet.mm")
target_link_libraries(material-sheet PRIVATE rasm-test-material magic_enum::magic_enum)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-material-shaders-tests lighting_test.mm look_test.mm properties_test.mm)
target_link_libraries(rasm-material-shaders-tests PRIVATE rasm-test-material rasm-test-metal)
target_metallib(rasm-material-shaders-tests SOURCES specimen.metal INCLUDE_TARGETS rasm-material-shaders)
catch2_suite(rasm-material-shaders-tests TIMEOUT 1800 SPEC "[ends],[native]")
set_property(DIRECTORY APPEND PROPERTY TEST_INCLUDE_FILES "${CMAKE_CURRENT_SOURCE_DIR}/order.cmake")
catch2_suite(rasm-material-shaders-tests GPU TIMEOUT 1800 SPEC "~[ends]~[native]")
set_property(DIRECTORY APPEND PROPERTY TEST_INCLUDE_FILES "${CMAKE_CURRENT_SOURCE_DIR}/order.cmake")
