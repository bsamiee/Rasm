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

project(rasm-imaging-color-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
include(Catch)
include("${CMAKE_SOURCE_DIR}/tests/support/cpp/metal/metallib.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

set(probe_library "${CMAKE_CURRENT_BINARY_DIR}/color_pipeline.metallib")
rasm_test_metallib(
    rasm-imaging-color-metallib
    "${probe_library}"
    SOURCES
        color_pipeline_probes.metal
        "${CMAKE_SOURCE_DIR}/libs/cpp/graphics/imaging/color/composite.metal"
        "${CMAKE_SOURCE_DIR}/libs/cpp/graphics/imaging/analysis/sorting.metal"
        "${CMAKE_SOURCE_DIR}/libs/cpp/graphics/imaging/analysis/statistics.metal"
)
add_executable(rasm-imaging-color-tests color_pipeline_test.mm analysis_test.mm)
target_compile_definitions(rasm-imaging-color-tests PRIVATE "RASM_TEST_METALLIB=\"${probe_library}\"")
target_link_libraries(rasm-imaging-color-tests PRIVATE rasm-test-metal rasm-test-catch2-main rasm-imaging-shaders magic_enum::magic_enum)
add_dependencies(rasm-imaging-color-tests rasm-imaging-color-metallib)
catch_discover_tests(rasm-imaging-color-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-imaging-color-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE PROPERTIES TIMEOUT 60 RESOURCE_LOCK rasm_gpu)
