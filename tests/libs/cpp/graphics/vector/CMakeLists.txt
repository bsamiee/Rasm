if(NOT APPLE OR NOT CMAKE_CXX_COMPILER_ID STREQUAL "AppleClang" OR NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()
if(CMAKE_OSX_ARCHITECTURES)
    if(NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64")
        return()
    endif()
elseif(NOT CMAKE_SYSTEM_PROCESSOR STREQUAL "arm64")
    return()
endif()

project(rasm-vector-raster-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED)
include(Catch)
include("${CMAKE_SOURCE_DIR}/tests/support/cpp/metal/metallib.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

set(library "${CMAKE_CURRENT_BINARY_DIR}/vector_raster.metallib")
rasm_test_metallib(rasm-vector-raster-tests-metallib "${library}" SOURCES vector_raster_probes.metal "${CMAKE_SOURCE_DIR}/libs/cpp/graphics/vector/winding.metal")
add_executable(rasm-vector-raster-tests vector_raster_test.mm)
target_compile_definitions(rasm-vector-raster-tests PRIVATE "RASM_TEST_METALLIB=\"${library}\"")
target_link_libraries(rasm-vector-raster-tests PRIVATE rasm-vector-shaders rasm-test-metal rasm-test-catch2 "$<TARGET_FILE:Catch2::Catch2WithMain>")
add_dependencies(rasm-vector-raster-tests rasm-vector-raster-tests-metallib)
catch_discover_tests(
    rasm-vector-raster-tests
    DISCOVERY_MODE PRE_TEST
    EXTRA_ARGS --warn=NoAssertions
    TEST_PREFIX "rasm-vector-raster-tests::"
    ADD_TAGS_AS_LABELS
    SKIP_IS_FAILURE
    PROPERTIES TIMEOUT 60 RESOURCE_LOCK rasm_gpu
)
