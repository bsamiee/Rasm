project(rasm-material-shaders-tests LANGUAGES CXX OBJCXX)

include("${CMAKE_SOURCE_DIR}/libs/cpp/graphics/materials/listing.cmake")

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-material-shaders-tests lighting_test.mm look_test.mm properties_test.mm)
target_sources(rasm-material-shaders-tests PRIVATE FILE_SET HEADERS FILES specimen.h)
target_link_libraries(rasm-material-shaders-tests PRIVATE rasm-test-material rasm-test-metal)
target_metallib(rasm-material-shaders-tests LISTING material_listing INTERFACE specimen.metal SOURCES specimen.metal INCLUDE_TARGETS rasm-material-shaders)
catch2_suite(rasm-material-shaders-tests TIMEOUT 1800 SPEC "[ends],[native]")
set_property(DIRECTORY APPEND PROPERTY TEST_INCLUDE_FILES "${CMAKE_CURRENT_SOURCE_DIR}/order.cmake")
catch2_suite(rasm-material-shaders-tests GPU TIMEOUT 1800 SPEC "~[ends]~[native]")
set_property(DIRECTORY APPEND PROPERTY TEST_INCLUDE_FILES "${CMAKE_CURRENT_SOURCE_DIR}/order.cmake")
